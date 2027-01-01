import Foundation

/// What makes a `.toolGroup` row stand for a stretch of a turn's work: the commands and
/// thoughts between two messages, one click away. What the model wrote is never in it. See
/// "Folded work" in `dev/quiet-transcript.md`.
struct TurnWork: Equatable {
    /// The row that opened the turn: its prompt, or a continuation divider.
    let turnID: String
    /// How long the whole turn took, on its last row; nil on the others, or when unknown.
    var elapsed: Double?
    /// The turn has no other row of work, so this one stands for all of it.
    var isWhole = false
    /// The turn hasn't ended: the model only moved on from this stretch.
    var isRunning = false

    static let idPrefix = "turn-work-"

    /// Gap between the row and what follows it.
    static let spacingAfter: CGFloat = 10
    /// What the row takes above an answer. A view that stops at the answer leaves this much of
    /// the work showing, and the row takes its place when the work folds.
    static let room: CGFloat = ToolGroupCardView.rowHeight + spacingAfter

    /// What the row opens with, or nil when the count of calls does.
    var title: String? {
        guard isWhole else { return nil }
        guard let elapsed, elapsed >= 1 else { return "Worked" }
        return "Worked for \(ComposerStatus.formatElapsed(elapsed))"
    }

    /// The turn's time on the last of several rows, which has only its own calls beside it.
    var total: String? {
        guard !isWhole, let elapsed, elapsed >= 1 else { return nil }
        return "\(ComposerStatus.formatElapsed(elapsed)) in total"
    }

    /// The row that opened the turn `rows` ends in.
    static func latestTurnID(in rows: some BidirectionalCollection<TranscriptItem>) -> String? {
        rows.last(where: opensTurn)?.id
    }

    static func opensTurn(_ item: TranscriptItem) -> Bool {
        switch item.payload {
        case .prompt: return item.isMainTurnPrompt
        case .continuation: return true
        default: return false
        }
    }
}

/// Times main turns from their journal records, one record at a time.
struct JournalTurnClock {
    private var running: (runID: String, start: Date)?

    /// The `turnElapsed` that goes before `record`'s own event, when it completes a turn.
    mutating func consume(_ record: [String: Any]) -> HostEvent? {
        guard let kind = record["kind"] as? String, let runID = record["run_id"] as? String else { return nil }
        switch kind {
        case "turn_started" where JournalBranches.isMainTurnStart(record) && record["aside"] as? Bool != true:
            running = ConversationTree.journalTime(record).map { (runID, $0) }
            return nil
        case "turn_completed":
            guard let running, running.runID == runID,
                  let end = ConversationTree.journalTime(record) else { return nil }
            self.running = nil
            return .turnElapsed(max(0, end.timeIntervalSince(running.start)))
        default:
            return nil
        }
    }
}

extension ToolGrouper.Projection {
    /// Fold each stretch of work between two messages into one row: `42 tools · 5 edits`.
    /// Messages stay where they are, so a wrong guess about which one is the answer can never
    /// hide it. Warnings, errors and questions split a stretch (`staysOutOfFolds`).
    ///
    /// A finished turn folds all of them. It is finished once its answer carries the copy
    /// action, which only `finishStreamingTurn` gives it. In any other turn a stretch folds
    /// when a message follows it, or when `closed` names it because one is about to
    /// (`foldsRunning`). Nothing folds while a call in it runs.
    ///
    /// `itemized` turns and `held` stretches are left alone: the document holds them while
    /// folding would take rows from under the reader (`TranscriptFolding`).
    func foldingWork(
        foldsRunning: Bool, closed: Set<String>, held: Set<String>,
        itemized: Set<String>, expanded: Set<String>, elapsed: [String: Double]
    ) -> Self {
        var rows: [TranscriptItem] = []
        var foldByRowID: [String: String] = [:]
        var copied = 0

        var start = 0
        while start < items.count {
            var end = start + 1
            while end < items.count, !Self.startsSegment(items[end]) { end += 1 }
            defer { start = end }
            let turn = items[start]
            let answer = itemized.contains(turn.id) ? nil : Self.foldableAnswerStart(in: items, turn: start..<end)
            guard answer != nil || (foldsRunning && TurnWork.opensTurn(turn)) else { continue }

            let work = Self.stretches(in: items, start + 1..<(answer ?? end), turnID: turn.id)
            let stretches = work.filter { Self.isFoldable(items[$0.rows]) }
            for (position, stretch) in stretches.enumerated() {
                let id = stretch.id
                let hidden = items[stretch.rows]
                if answer == nil {
                    guard stretch.messageRowID != nil, !held.contains(id),
                          stretch.leadsToMessage || closed.contains(id), !hidden.contains(where: Self.isLive)
                    else { continue }
                }
                let isLast = position == stretches.count - 1
                let standing = TurnWork(
                    turnID: turn.id, elapsed: answer != nil && isLast ? elapsed[turn.id] : nil,
                    isWhole: answer != nil && work.count == 1, isRunning: answer == nil)
                rows += items[copied..<stretch.rows.lowerBound]
                copied = stretch.rows.upperBound

                // Calls with nothing around them are one row already: it only gets the label.
                if let first = hidden.first, case .toolGroup(let group) = first.payload, Self.isLoneGroup(hidden) {
                    rows.append(TranscriptItem(
                        id: first.id, payload: .toolGroup(group.standing(for: standing)),
                        // Before a turn's first message nothing set the gap as the answer
                        // landed, and it must not change under it now.
                        spacingAfter: group.isExpanded || stretch.messageRowID == nil
                            ? first.spacingAfter : TurnWork.spacingAfter,
                        revision: first.revision))
                    rows += hidden.dropFirst()
                    continue
                }
                let isExpanded = expanded.contains(id)
                rows.append(TranscriptItem(
                    id: id,
                    payload: .toolGroup(Self.foldPayload(for: hidden, isExpanded: isExpanded, work: standing)),
                    spacingAfter: TurnWork.spacingAfter))
                if isExpanded {
                    rows += hidden
                } else {
                    for row in hidden { foldByRowID[row.id] = id }
                }
            }
        }
        guard copied > 0 else { return self }
        rows += items[copied...]
        return pointingHiddenRows(foldByRowID, items: rows)
    }

    /// This projection showing `items`, with every raw row pointed at the fold that hides
    /// what drew it. `foldByRowID` names the fold of each hidden row.
    func pointingHiddenRows(_ foldByRowID: [String: String], items: [TranscriptItem]) -> Self {
        var owners = groupIDByRawItemID
        for (raw, owner) in groupIDByRawItemID {
            if let fold = foldByRowID[owner] { owners[raw] = fold }
        }
        for (raw, note) in narrationIDByRawItemID {
            if let fold = foldByRowID[note] { owners[raw] = fold }
        }
        owners.merge(foldByRowID) { _, fold in fold }
        return Self(items: items, groupIDByRawItemID: owners, narrationIDByRawItemID: narrationIDByRawItemID)
    }

    /// Side questions bound a segment too: they are a turn of their own, never folded.
    static func startsSegment(_ item: TranscriptItem) -> Bool {
        if case .prompt(_, _, true) = item.payload { return true }
        return TurnWork.opensTurn(item)
    }

    /// Where the answer of `turn` starts, once everything above it can fold.
    static func foldableAnswerStart(in items: [TranscriptItem], turn: Range<Int>) -> Int? {
        let rows = turn.lowerBound + 1..<turn.upperBound
        guard TurnWork.opensTurn(items[turn.lowerBound]), let answer = finishedAnswerStart(in: items, rows),
              !items[rows.lowerBound..<answer].contains(where: isLive)
        else { return nil }
        return answer
    }

    /// The first row of the last message in `range` that carries the copy action.
    private static func finishedAnswerStart(in items: [TranscriptItem], _ range: Range<Int>) -> Int? {
        guard let last = items[range].lastIndex(where: { item in
            switch item.payload {
            case .answerActions, .prose(_, _, _, true, _, _): return item.depth == 0
            default: return false
            }
        }), let key = Narration.messageID(for: items[last]) else { return nil }
        return Narration.messageStart(key, endingAt: last, in: items)
    }

    static func isLive(_ item: TranscriptItem) -> Bool {
        if case .toolGroup(let group) = item.payload { return group.runningCount > 0 }
        return ToolGrouper.isActive(item) || item.isStreamingThought
    }

    /// Top-level rows no fold ever hides: warnings, errors (still in place once a retry got
    /// past them), and messages the user sent.
    static func staysOutOfFolds(_ item: TranscriptItem) -> Bool {
        switch item.payload {
        case .tool: return !item.inlineQuestions.isEmpty
        case .prompt: return !Narration.isRoutineEvent(item)
        case .note(_, .warning), .note(_, .error), .note(_, .resolvedError), .status, .continuation, .fork: return true
        default: return false
        }
    }

    /// The rows between two messages, or between a message and a row that stays.
    struct Stretch {
        /// Named after the message it follows and, when a warning or what the user said splits
        /// the work under one message, its place there. Calls joining it don't change that.
        let id: String
        let rows: Range<Int>
        /// The first row of the message it follows; nil before the turn's first.
        let messageRowID: String?
        /// A message comes after it, so the model has moved on.
        let leadsToMessage: Bool
    }

    /// The stretches of `range` with a call in them, in order.
    static func stretches(in items: [TranscriptItem], _ range: Range<Int>, turnID: String) -> [Stretch] {
        // Whether a message comes at or after each row of `range`, or right after it.
        var messageFollows = [Bool](repeating: false, count: range.count + 1)
        messageFollows[range.count] = items.indices.contains(range.upperBound)
            && Narration.messageID(for: items[range.upperBound]) != nil
        for index in range.reversed() {
            messageFollows[index - range.lowerBound] = messageFollows[index - range.lowerBound + 1]
                || isMessage(items[index])
        }

        var found: [Stretch] = []
        var messageRowID: String?
        var start = range.lowerBound
        var parentStays = false
        var seen: [String: Int] = [:]
        func close(at end: Int) {
            guard start < end, items[start..<end].contains(where: Narration.isToolLike) else { return }
            let base = messageRowID.map(WorkSection.id(forFirstRowID:)) ?? TurnWork.idPrefix + turnID
            seen[base, default: 0] += 1
            found.append(Stretch(
                id: seen[base] == 1 ? base : "\(base)#\(seen[base]!)", rows: start..<end, messageRowID: messageRowID,
                leadsToMessage: messageFollows[end - range.lowerBound]))
        }
        for index in range {
            let item = items[index]
            if item.depth == 0 { parentStays = isMessage(item) || staysOutOfFolds(item) }
            guard parentStays else { continue }
            close(at: index)
            start = index + 1
            if let key = messageKey(item), index == range.lowerBound || messageKey(items[index - 1]) != key {
                messageRowID = item.id
            }
        }
        close(at: range.upperBound)
        return found
    }

    /// Something the model wrote, in full or as a dimmed note.
    private static func isMessage(_ item: TranscriptItem) -> Bool { messageKey(item) != nil }

    private static func messageKey(_ item: TranscriptItem) -> String? {
        if case .narration(let note) = item.payload { return note.messageID }
        return Narration.messageID(for: item)
    }

    /// Whether `rows` are work worth one row: a few of them, or what is one already.
    private static func isFoldable(_ rows: ArraySlice<TranscriptItem>) -> Bool {
        rows.count > 1 || rows.first.map { EarlierSteps.isRow($0) || isLoneGroup(rows) } == true
    }

    private static func isLoneGroup(_ rows: ArraySlice<TranscriptItem>) -> Bool {
        guard let first = rows.first, case .toolGroup(let group) = first.payload, group.sectionTitle == nil,
              group.section == nil, !group.isLiveHeading else { return false }
        return rows.dropFirst().allSatisfy { $0.depth > 0 }
    }

    /// The stretches of a finished turn that fold, for a pass that leaves them alone.
    static func foldableRuns(in items: [TranscriptItem], _ range: Range<Int>) -> [Range<Int>] {
        stretches(in: items, range, turnID: "").map(\.rows).filter { isFoldable(items[$0]) }
    }

    /// What a row standing for `rows` says about them: a stretch of work (`work`) or the
    /// steps in it (`section`).
    static func foldPayload(
        for rows: ArraySlice<TranscriptItem>, isExpanded: Bool,
        work: TurnWork? = nil, section: WorkSection? = nil
    ) -> ToolGroupPayload {
        var entries: [ToolGroupEntry] = []
        var steps: [ToolGroupPayload.WorkStep] = []
        var notes = 0
        var lastMessage: String?
        for item in rows where item.depth == 0 {
            switch item.payload {
            case .tool(let call, _):
                entries.append(ToolGroupEntry(id: item.id, content: .tool(call), depth: 0))
                steps.append(.entry(entries[entries.count - 1]))
            case .diff(let diff, _):
                entries.append(ToolGroupEntry(id: item.id, content: .diff(diff), depth: 0))
                steps.append(.entry(entries[entries.count - 1]))
            // An open section's own rows follow it and count themselves.
            case .toolGroup(let group) where group.section != nil && group.isExpanded:
                continue
            case .toolGroup(let group):
                entries += group.entries
                notes += group.noteCount
                if group.isWorkGroup {
                    // Markers stand for rows in the sections beside it, which add their own.
                    steps += group.workSteps.filter { if case .marker = $0 { false } else { true } }
                } else {
                    steps.append(.toolGroup(
                        id: item.id, summary: group.plainSummaryText, elapsed: group.formattedTotalElapsed,
                        failedCount: group.failedCount, succeededCount: group.succeededCount))
                }
            case .narration(let note):
                notes += 1
                lastMessage = note.messageID
                steps.append(.note(id: item.id, excerpt: note.excerpt, referenceDefinitions: note.referenceDefinitions))
            default:
                // A message counts once, however many rows it takes.
                guard let key = Narration.messageID(for: item), key != lastMessage else { continue }
                lastMessage = key
                notes += 1
                if case .prose(let markdown, let definitions, _, _, _, _) = item.payload {
                    steps.append(.note(id: item.id, excerpt: markdown, referenceDefinitions: definitions))
                }
            }
        }
        return ToolGroupPayload(
            entries: entries, isExpanded: isExpanded, noteCount: notes, workSteps: steps, turnWork: work,
            section: section)
    }
}

extension Narration {
    /// The first row of message `key`, whose last row is at `end`.
    static func messageStart(_ key: String, endingAt end: Int, in items: [TranscriptItem]) -> Int {
        var start = end
        while start > 0, messageID(for: items[start - 1]) == key { start -= 1 }
        return start
    }

    /// Whether the answer that starts at `index` stands right below work: the row it folded
    /// into, or the rows that one will stand for.
    static func followsWork(_ index: Int, in items: [TranscriptItem]) -> Bool {
        for item in items[..<index].reversed() where item.depth == 0 {
            // What is above belongs to another turn.
            if ToolGrouper.Projection.startsSegment(item) { return false }
            if isToolLike(item) { return true }
            if messageID(for: item) != nil || ToolGrouper.Projection.staysOutOfFolds(item) {
                return false
            }
        }
        return false
    }

    /// A job reporting back (whatever its exit code), not someone asking for something.
    static func isRoutineEvent(_ item: TranscriptItem) -> Bool {
        item.promptSource == "event_group" || item.eventCard?.quiet == true
    }

    /// The write-up that the message at `index` only signs off, or nil when that message is
    /// the answer. A late report from a job or a reviewer often ends a turn in "nothing else
    /// to change", under the answer it follows. Sizes are judged as in Results
    /// (`SessionResults.isFuller`).
    ///
    /// Only replies the model stopped on count: a tool call between the two makes the earlier
    /// one a progress note, and one that answers a mid-turn message is that message's.
    static func fullerReply(
        before index: Int, in items: [TranscriptItem]
    ) -> (messageID: String, index: Int)? {
        guard items.indices.contains(index), let key = messageID(for: items[index]) else { return nil }
        var end = index + 1
        while end < items.count, messageID(for: items[end]) == key { end += 1 }

        var found: [(messageID: String, index: Int, size: Int)] = []
        var scan = index - 1
        scanning: while scan >= 0 {
            let item = items[scan]
            if let key = messageID(for: item) {
                let start = messageStart(key, endingAt: scan, in: items)
                // One sent on purpose stands in full by itself; the last word leads.
                if !isToUser(messageID: key) {
                    found.append((key, start, fullMarkdown(of: items[start...scan]).utf8.count))
                }
                scan = start - 1
                continue
            }
            switch item.payload {
            case .thinking, .note, .continuation(.background): break
            // A reply to a non-zero exit may be news ("CI failed"), however short.
            case .prompt where isRoutineEvent(item) && item.eventCard?.nonZeroExits == 0: break
            // A job's completion notice, not a call the model made.
            case .tool where !isToolLike(item): break
            default:
                if isSteeringPrompt(item), found.last?.index == scan + 1 { found.removeLast() }
                break scanning
            }
            scan -= 1
        }
        guard let longest = found.max(by: { $0.size < $1.size }),
              SessionResults.isFuller(longest.size, than: fullMarkdown(of: items[index..<end]).utf8.count)
        else { return nil }
        return (longest.messageID, longest.index)
    }

    /// Where the latest answer starts for a reader: the fuller reply when the last message
    /// only signs it off, else that message (`latestAnswerStart`).
    static func leadingAnswerStart(in items: [TranscriptItem]) -> (messageID: String, index: Int)? {
        guard let latest = latestAnswerStart(in: items) else { return nil }
        return fullerReply(before: latest.index, in: items) ?? latest
    }
}
