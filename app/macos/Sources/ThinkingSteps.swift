import Foundation

/// Steps a model only titled (`ThinkingPayload.caption`), merged into one line over all their
/// calls: `Watching results · 5 earlier steps`. The line names the latest step, stays where
/// the first one was and never wraps, so the next step only changes its text. Expanded, it
/// stands above every title with its own calls, just as they are without it.
struct ThinkingSteps: Equatable {
    /// Steps with a title, the latest included.
    var count: Int
    var isExpanded: Bool

    static let idPrefix = "steps-"

    /// Named after the first title's row, which the line takes the place of.
    static func id(forFirstRowID rowID: String) -> String { idPrefix + rowID }

    /// The line's text after the title, or all of it when the titles are listed below.
    var label: String {
        if isExpanded { return "\(count) steps" }
        return count == 2 ? "1 earlier step" : "\(count - 1) earlier steps"
    }

    /// Whether the title at `rawID` is part of a line above it, so it no longer parts the
    /// calls around it. The first one still does: calls before it belong to no step.
    static func isMerged(_ rawID: String, owners: [String: String]) -> Bool {
        guard let owner = owners[rawID], owner.hasPrefix(idPrefix) else { return false }
        return owner != id(forFirstRowID: rawID)
    }

    /// Merge each run of titled steps in `rows`: two titles or more with nothing but calls
    /// between and after them. A written-out thought, a message or a note ends a run. Taking
    /// the titles out from between the calls is all it takes for them to group as one run.
    ///
    /// `owners` maps every title taken out to its line.
    static func merge(
        _ rows: [TranscriptItem], expanded: Set<String>
    ) -> (rows: [TranscriptItem], owners: [String: String]) {
        var out: [TranscriptItem] = []
        out.reserveCapacity(rows.count)
        var owners: [String: String] = [:]
        var index = 0
        while index < rows.count {
            guard case .thinking(let first) = rows[index].payload, let caption = first.caption else {
                out.append(rows[index])
                index += 1
                continue
            }
            let start = index
            var titles = [start]
            var wordless: Set<Int> = []
            // A title that has only just started has no words yet: the one before stands.
            var latest = first
            var count = caption.isEmpty ? 0 : 1
            index += 1
            while index < rows.count {
                if case .thinking(let thought) = rows[index].payload {
                    guard let caption = thought.caption else { break }
                    titles.append(index)
                    if caption.isEmpty {
                        wordless.insert(index)
                    } else {
                        latest = thought
                        count += 1
                    }
                } else if rows[index].depth == 0, !Narration.isToolLike(rows[index]) {
                    break
                }
                index += 1
            }
            guard count > 1 else {
                // A second title without words gets no row, or it would leave again with them.
                out += (start..<index).lazy.filter { !wordless.contains($0) }.map { rows[$0] }
                continue
            }
            let lineID = id(forFirstRowID: rows[start].id)
            let isExpanded = expanded.contains(lineID)
            latest.steps = ThinkingSteps(count: count, isExpanded: isExpanded)
            // Open, the title below says it is still arriving.
            if isExpanded { latest.isStreaming = false }
            out.append(TranscriptItem(
                id: lineID, payload: .thinking(latest), spacingAfter: 0, turnID: rows[start].turnID))
            if isExpanded {
                out += rows[start..<index]
            } else {
                for title in titles { owners[rows[title].id] = lineID }
                out += rows[start..<index].lazy.filter { $0.kind != .thinking }
            }
        }
        return (out, owners)
    }
}

extension TranscriptItem {
    /// This row's thought, when a block of thinking starting with `text` right after it carries
    /// on in the same row. The model often thinks in several blocks with nothing between them,
    /// which read as one. Titles stay apart, for the calls they head (`ThinkingSteps`).
    func thoughtContinued(by text: String) -> ThinkingPayload? {
        guard depth == 0, case .thinking(let thought) = payload, !thought.isStreaming, thought.caption == nil,
              let first = text.first(where: { !$0.isWhitespace }), !"*_#".contains(first) else { return nil }
        return thought
    }
}

extension ThinkingPayload {
    /// This thought and the next block of it, which took its own time.
    func continued(by block: ThinkingPayload) -> ThinkingPayload {
        var whole = block
        whole.text = text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + block.text
        whole.elapsedSeconds = elapsedSeconds.map { $0 + (block.elapsedSeconds ?? 0) } ?? block.elapsedSeconds
        return whole
    }
}
