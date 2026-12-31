import Foundation

/// The steps of a running turn that the model has moved on from, in one row over the step it is
/// on: `3 earlier steps`. A step is a written-out thought and the calls it led to. The latest
/// stays open while its calls run, so what they are for can be read; it joins the row once the
/// next thought starts. Titles alone have their own line (`ThinkingSteps`).
enum EarlierSteps {
    static let idPrefix = "earlier-steps-"

    /// Named after the first thought folded, which stays the first as more join.
    static func id(forFirstThoughtID thoughtID: String) -> String { idPrefix + thoughtID }

    static func title(count: Int) -> String { count == 1 ? "1 earlier step" : "\(count) earlier steps" }

    static func isRow(_ item: TranscriptItem) -> Bool { item.id.hasPrefix(idPrefix) }

    /// Whether `item` can be part of a run of steps: thoughts, calls, and what is under them.
    static func belongsToRun(_ item: TranscriptItem) -> Bool {
        item.depth > 0 || item.kind == .thinking || Narration.isToolLike(item)
    }

    /// Whether `item` starts a step. A title that has no words yet doesn't.
    static func startsStep(_ item: TranscriptItem) -> Bool {
        item.depth == 0 && item.kind == .thinking && item.isWordlessTitle != true
    }

    /// The step at the end of `rows` as shown, and the row it joins when the next one starts.
    static func current(in rows: [TranscriptItem]) -> (thoughtID: String, rowIDs: [String], groupID: String)? {
        var start: Int?
        var first: Int?
        var index = rows.count - 1
        while index >= 0, belongsToRun(rows[index]) || LiveHeading.isOwnRow(rows[index]) {
            if isRow(rows[index]) { break }
            if startsStep(rows[index]) {
                start = start ?? index
                first = index
            }
            index -= 1
        }
        guard let start, let first else { return nil }
        let rowIDs = rows[start...].filter { !LiveHeading.isOwnRow($0) && !ToolGrouper.Projection.isLive($0) }.map(\.id)
        let groupID = index >= 0 && isRow(rows[index]) ? rows[index].id : id(forFirstThoughtID: rows[first].id)
        return (rows[start].id, rowIDs, groupID)
    }
}

extension ToolGrouper.Projection {
    /// Keep the current step until a message closes it. `closing` names the thought just before
    /// that message lands, so the first line is laid out below the final summary.
    ///
    /// Calls still running keep their rows, and a run of titles alone is left to
    /// `ThinkingSteps`. `held` steps (by their thought's ID) stay: the reader is using them.
    /// With `foldsTurns`, a turn about to fold into "Worked for" keeps its steps apart, so
    /// opening that shows them at once.
    func foldingEarlierSteps(
        held: Set<String>, expanded: Set<String>, foldsTurns: Bool, itemized: Set<String>, closing: String?
    ) -> Self {
        var rows: [TranscriptItem] = []
        var foldByRowID: [String: String] = [:]
        var copied = 0
        var start = 0
        while start < items.count {
            var end = start + 1
            while end < items.count, !Self.startsSegment(items[end]) { end += 1 }
            defer { start = end }
            var foldsWithTurn: [Range<Int>] = []
            if foldsTurns, !itemized.contains(items[start].id),
               let answer = Self.foldableAnswerStart(in: items, turn: start..<end) {
                foldsWithTurn = Self.foldableRuns(in: items, start + 1..<answer)
            }

            var index = start
            while index < end {
                guard EarlierSteps.belongsToRun(items[index]) else {
                    index += 1
                    continue
                }
                let runStart = index
                while index < end, EarlierSteps.belongsToRun(items[index]) { index += 1 }
                // Only those: work without calls has no "Worked for", and stays as it was.
                if foldsWithTurn.contains(where: { $0.contains(runStart) }) { continue }
                let thoughts = Self.stepStarts(in: items, runStart..<index)
                guard let first = thoughts.first, let latest = thoughts.last else { continue }
                let followedByText = index < end && Narration.messageID(for: items[index]) != nil
                let closed = (followedByText || items[latest].id == closing)
                    && items[first..<index].contains(where: Narration.isToolLike)
                guard closed || thoughts.count > 1 else { continue }
                let boundary = closed ? index : latest

                let id = EarlierSteps.id(forFirstThoughtID: items[first].id)
                let isExpanded = expanded.contains(id)
                var folded: [TranscriptItem] = []
                var kept: [TranscriptItem] = []
                var count = 0
                for (step, next) in zip(thoughts, thoughts.dropFirst() + [index]) where step < boundary {
                    guard !held.contains(items[step].id) else {
                        kept += items[step..<next]
                        continue
                    }
                    if case .thinking(let thought) = items[step].payload { count += thought.steps?.count ?? 1 }
                    var row = step
                    while row < next {
                        var blockEnd = row + 1
                        while blockEnd < next, items[blockEnd].depth > items[row].depth { blockEnd += 1 }
                        let block = items[row..<blockEnd]
                        let isLive = block.contains(where: Self.isLive)
                        if !isLive { folded += block }
                        if isLive || isExpanded { kept += block }
                        row = blockEnd
                    }
                }
                guard count > 0 else { continue }
                rows += items[copied..<first]
                let title = closed && kept.isEmpty && !isExpanded
                    ? (count == 1 ? "1 step" : "\(count) steps") : EarlierSteps.title(count: count)
                rows.append(TranscriptItem(
                    id: id,
                    payload: .toolGroup(Self.foldPayload(
                        for: folded[...], isExpanded: isExpanded, section: WorkSection(title: title, openTitle: title))),
                    spacingAfter: closed ? TurnWork.spacingAfter : 6))
                rows += kept
                if !isExpanded { for row in folded { foldByRowID[row.id] = id } }
                copied = boundary
            }
        }
        guard copied > 0 else { return self }
        rows += items[copied...]
        return pointingHiddenRows(foldByRowID, items: rows)
    }

    /// Where the steps of a run start; none when it has only titles. An open line of titles
    /// (`ThinkingSteps`) is one step with the titles listed under it.
    private static func stepStarts(in items: [TranscriptItem], _ run: Range<Int>) -> [Int] {
        var starts: [Int] = []
        var hasWrittenOut = false
        var isInOpenTitles = false
        for index in run where EarlierSteps.startsStep(items[index]) {
            guard case .thinking(let thought) = items[index].payload else { continue }
            if thought.caption == nil {
                hasWrittenOut = true
                isInOpenTitles = false
            } else if isInOpenTitles {
                continue
            } else if thought.steps?.isExpanded == true {
                isInOpenTitles = true
            }
            starts.append(index)
        }
        return hasWrittenOut ? starts : []
    }
}
