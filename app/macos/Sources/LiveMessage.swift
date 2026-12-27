import CoreGraphics
import Foundation
import QuartzCore

/// The assistant message being written: what of it has settled into rows, and the draft row
/// for the block still open.
///
/// Decides on Markdown alone. The view appends and replaces the rows handed back, and
/// schedules the draft's timer.
final class LiveMessage {
    let id: String
    private let settler = MarkdownSettler()
    /// Rows handed out for settled blocks. The draft's rows take the next indexes, so settling
    /// its block updates them in place.
    private var settledCount = 0
    private var codeGroups = MessageRows.CodeGroups()
    private var draft: Draft?
    private var isDraftWaiting = false
    /// Where the complete lines ended when an open fence was last looked at.
    private var fenceSeenTo: Int?
    private let clock: () -> TimeInterval

    /// What the rows for the block still being written show.
    private struct Draft {
        enum Content {
            case prose(String)
            /// The code of each chunk. All but the last are full.
            case code([String])
        }

        let content: Content
        let shownAt: TimeInterval

        var markdown: String? {
            if case .prose(let markdown) = content { return markdown }
            return nil
        }

        var chunks: [String] {
            if case .code(let chunks) = content { return chunks }
            return []
        }

        var rowCount: Int { markdown == nil ? chunks.count : 1 }
        /// How long to leave between updates for the work each one takes: laying out the row that
        /// grows, and for code also parsing the whole block again.
        var updateCost: TimeInterval {
            let laidOut = (markdown ?? chunks.last ?? "").utf8.count
            let parsed = chunks.reduce(0) { $0 + $1.utf8.count }
            return max(Double(laidOut) / 40_000, Double(parsed) / 400_000)
        }
    }

    init(id: String, clock: @escaping () -> TimeInterval = CACurrentMediaTime) {
        self.id = id
        self.clock = clock
    }

    // MARK: Text arriving

    /// Take in a piece of the message, returning the blocks it completed for `settle`.
    func append(_ delta: String) -> [MarkdownBlock] { settler.append(delta) }

    struct Settled {
        /// The gap a heading wants above it, for the row already there.
        var gapAbove: (rowID: String, spacing: CGFloat)?
        /// The draft's rows with their finished block.
        var draftedRows: [TranscriptItem] = []
        var newRows: [TranscriptItem] = []
        /// How many of `newRows`, from the first, the reader has already read in the draft.
        var shownCount = 0
    }

    /// Turn finished blocks into rows. Rows above must have their final height first: see
    /// `settleRowsAbove` in the view.
    func settle(_ blocks: [MarkdownBlock]) -> Settled {
        var settled = Settled()
        settled.newRows.reserveCapacity(blocks.count)
        let draftEnd = settledCount + (draft?.rowCount ?? 0)
        // A list with code inside settles as several rows: the words already read in the
        // draft move into them as they are rather than typing out again.
        settled.shownCount = max(0, MarkdownDraft.countShown(of: blocks, draft: draft?.markdown) - 1)
        draft = nil
        isDraftWaiting = false

        for block in blocks {
            let index = settledCount
            settledCount += 1
            // Mirrors `flatten`: a heading pulls the previous row of the message further away.
            // Only rows below that row (the heading itself) move, so settled text never jumps.
            if index > 0, let before = TranscriptMarkdown.rowSpacingBefore(block) {
                if let previous = settled.newRows.last {
                    settled.newRows[settled.newRows.count - 1] =
                        previous.withSpacingAfter(max(previous.spacingAfter, before))
                } else if let drafted = settled.draftedRows.last {
                    settled.draftedRows[settled.draftedRows.count - 1] =
                        drafted.withSpacingAfter(max(drafted.spacingAfter, before))
                } else {
                    settled.gapAbove = (MessageRows.rowID(messageID: id, blockIndex: index - 1), before)
                }
            }
            let row = MessageRows.row(
                for: block, messageID: id, blockIndex: index, copyMarkdown: nil, codeGroups: &codeGroups)
            if index < draftEnd {
                settled.draftedRows.append(row)
            } else {
                settled.newRows.append(row)
            }
        }
        return settled
    }

    // MARK: The block still open

    /// Words held back until the draft may change again.
    struct DraftTimer {
        fileprivate let blockIndex: Int
        fileprivate let messageID: String
        let delay: TimeInterval
    }

    enum DraftUpdate {
        case unchanged
        case waiting(DraftTimer)
        case newRow(TranscriptItem)
        case grown(TranscriptItem)
        /// Lines of an open code fence. One past `maxCodeLinesPerItem` goes on in another row.
        case code(changed: [TranscriptItem], new: [TranscriptItem])
    }

    /// Show what is certain of the block still being written, so a long paragraph, list or code
    /// block appears as the model writes it instead of once it is finished.
    func updateDraft(minimumInterval: TimeInterval, includesProse: Bool = true) -> DraftUpdate {
        guard !isDraftWaiting else { return .unchanged }
        // Each update lays the whole row out again: space them further apart as it grows. A new
        // row never waits: callers place rows below the answer as soon as its text is fed.
        if let draft, minimumInterval > 0 {
            // Code comes a line at a time, and highlighting it takes a moment between updates.
            let shortest = draft.chunks.isEmpty ? minimumInterval : minimumInterval * 2
            let interval = max(shortest, draft.updateCost)
            let wait = draft.shownAt + interval - clock()
            if wait > 0 {
                isDraftWaiting = true
                return .waiting(DraftTimer(blockIndex: settledCount, messageID: id, delay: wait))
            }
        }
        if settler.isInsideFence {
            guard fenceSeenTo != settler.completeLineEnd else { return .unchanged }
            fenceSeenTo = settler.completeLineEnd
        }
        let tail = settler.unsettledTail
        if let chunks = MarkdownDraft.codeChunks(of: tail) { return updateCodeDraft(chunks) }
        guard includesProse, !settler.isInsideFence else { return .unchanged }
        // Never take back text already on screen.
        guard draft?.chunks.isEmpty ?? true,
              let markdown = MarkdownDraft.stablePrefix(of: tail),
              markdown.utf8.count > draft?.markdown?.utf8.count ?? 0
        else { return .unchanged }
        let isNew = draft == nil
        draft = Draft(content: .prose(markdown), shownAt: clock())
        let row = MessageRows.row(
            for: .prose(markdown: markdown, referenceDefinitions: ""),
            messageID: id, blockIndex: settledCount, copyMarkdown: nil, codeGroups: &codeGroups)
        return isNew ? .newRow(row) : .grown(row)
    }

    private func updateCodeDraft(_ blocks: [MarkdownBlock]) -> DraftUpdate {
        let shown = draft?.chunks ?? []
        let chunks = blocks.compactMap { block -> String? in
            if case .codeBlock(_, let code, _, _, _, _) = block { return code }
            return nil
        }
        guard draft?.markdown == nil, chunks.count >= shown.count, chunks != shown else { return .unchanged }
        // Settling numbers the groups for good.
        var groups = codeGroups
        let rows = blocks.enumerated().map { offset, block in
            MessageRows.row(
                for: block, messageID: id, blockIndex: settledCount + offset, copyMarkdown: nil, codeGroups: &groups)
        }
        draft = Draft(content: .code(chunks), shownAt: clock())
        // Full chunks aren't laid out again: until the block settles, their Copy button gives
        // the code there was when they filled up.
        let changed = shown.indices.filter {
            shown[$0] != chunks[$0] || ($0 == shown.count - 1 && chunks.count > shown.count)
        }
        return .code(changed: changed.map { rows[$0] }, new: Array(rows[shown.count...]))
    }

    var isDraftingCode: Bool { draft?.chunks.isEmpty == false }

    /// The row the block still being written grows in, if any of it shows yet.
    var draftRowID: String? {
        draft.map { MessageRows.rowID(messageID: id, blockIndex: settledCount + $0.rowCount - 1) }
    }

    /// Text has stopped arriving: the draft's row with its last word, which `updateDraft` holds
    /// back in case more of it is coming. Nil if that adds nothing. Never starts a row: callers
    /// place rows below the answer only when they feed it text.
    func pausedDraft() -> TranscriptItem? {
        guard let shown = draft?.markdown, !settler.isInsideFence,
              let markdown = MarkdownDraft.pausedPrefix(of: settler.unsettledTail),
              markdown.utf8.count > shown.utf8.count
        else { return nil }
        draft = Draft(content: .prose(markdown), shownAt: clock())
        return MessageRows.row(
            for: .prose(markdown: markdown, referenceDefinitions: ""),
            messageID: id, blockIndex: settledCount, copyMarkdown: nil, codeGroups: &codeGroups)
    }

    /// The timer went off: whether the block it waited for is still being written.
    func draftDue(_ timer: DraftTimer) -> Bool {
        guard timer.messageID == id, timer.blockIndex == settledCount else { return false }
        isDraftWaiting = false
        return true
    }

    // MARK: Finishing

    /// No more text is coming: the blocks left over, for `settle`.
    func finish() -> [MarkdownBlock] { settler.finish() }

    struct Final {
        /// What the turn's end offers to copy; nil if no row came of the text.
        let answer: LiveTurn.Answer?
        /// Every row of the message as the complete document reads, which the rows on
        /// display are brought in line with.
        let rows: [TranscriptItem]
        /// Rows on display the finished message has no block for, last first.
        let extraRowIDs: [String]
    }

    /// The finished message, or nil if it never had any text. Call once `finish`'s blocks
    /// have settled.
    ///
    /// Every prose block carries the whole answer's Markdown for right-click "Copy Answer as
    /// Markdown". The visible copy icon is attached once per turn when it completes, so
    /// narration before tool calls stays uncluttered.
    func finalRows() -> Final? {
        // A draft no block claimed is one row too many.
        if let draft {
            settledCount += draft.rowCount
            self.draft = nil
        }
        let markdown = settler.fullMarkdown
        guard !markdown.isEmpty else { return nil }
        let rows = MessageRows.rows(from: settler.lastParsedBlocks, messageID: id, copyMarkdown: markdown)
        assert(rows.count <= settledCount, "expected finish() to have returned all remaining blocks")
        let extra = rows.count < settledCount
            ? (rows.count..<settledCount).reversed().map { MessageRows.rowID(messageID: id, blockIndex: $0) }
            : []
        let answer = rows.last.map { LiveTurn.Answer(messageID: id, lastRowID: $0.id, markdown: markdown) }
        return Final(answer: answer, rows: rows, extraRowIDs: extra)
    }
}

/// The transcript rows of an assistant message, one per Markdown block.
enum MessageRows {
    /// Ties the chunks of a long code block together.
    struct CodeGroups {
        fileprivate var count = 0
        fileprivate var openID: String?
    }

    static func rowID(messageID: String, blockIndex: Int) -> String {
        "\(messageID)-b\(blockIndex)"
    }

    static func rows(
        from blocks: [MarkdownBlock],
        messageID: String,
        copyMarkdown: String
    ) -> [TranscriptItem] {
        var result: [TranscriptItem] = []
        result.reserveCapacity(blocks.count)
        var codeGroups = CodeGroups()
        for (blockIndex, block) in blocks.enumerated() {
            if blockIndex > 0, let before = TranscriptMarkdown.rowSpacingBefore(block) {
                let prev = result[result.count - 1]
                result[result.count - 1] = prev.withSpacingAfter(max(prev.spacingAfter, before))
            }
            result.append(row(
                for: block,
                messageID: messageID,
                blockIndex: blockIndex,
                copyMarkdown: copyMarkdown,
                codeGroups: &codeGroups))
        }
        return result
    }

    fileprivate static func row(
        for block: MarkdownBlock,
        messageID: String,
        blockIndex: Int,
        copyMarkdown: String?,
        codeGroups: inout CodeGroups
    ) -> TranscriptItem {
        let itemID = rowID(messageID: messageID, blockIndex: blockIndex)
        switch block {
        case .prose(let proseMD, let refDefs, let indent, let quoteCopyText):
            codeGroups.openID = nil
            return TranscriptItem(
                id: itemID,
                payload: .prose(
                    markdown: proseMD,
                    referenceDefinitions: refDefs,
                    copyMarkdown: copyMarkdown,
                    indent: indent,
                    quoteCopyText: quoteCopyText),
                spacingAfter: TranscriptMarkdown.rowSpacingAfter(block))
        case .codeBlock(let lang, let code, let fullCode, let chunkIdx, let totalChunks, let indent):
            if chunkIdx == 0 {
                codeGroups.openID = "\(messageID)-code-\(codeGroups.count)"
                codeGroups.count += 1
            }
            let isLastChunk = (chunkIdx == totalChunks - 1)
            return TranscriptItem(
                id: itemID,
                payload: .codeBlock(
                    language: lang,
                    code: code,
                    fullCopyCode: fullCode,
                    showHeader: chunkIdx == 0,
                    groupID: totalChunks > 1 ? codeGroups.openID : nil,
                    indent: indent),
                spacingAfter: isLastChunk ? 10 : 0)
        case .table(let table):
            codeGroups.openID = nil
            return TranscriptItem(
                id: itemID,
                payload: .table(table),
                spacingAfter: TranscriptMarkdown.rowSpacingAfter(block))
        }
    }

    // MARK: Bringing a streamed row in line with the finished message

    enum Difference {
        case identical
        /// Only what copying gives, which isn't drawn.
        case proseMetadataOnly
        case contentChanged
    }

    static func difference(from existing: TranscriptItem, to expected: TranscriptItem) -> Difference {
        let spacingMatches = abs(existing.spacingAfter - expected.spacingAfter) < 0.001
        switch (existing.payload, expected.payload) {
        case (
            .prose(let m1, let r1, let c1, _, let i1, let q1),
            .prose(let m2, let r2, let c2, _, let i2, let q2)
        ):
            guard m1 == m2 && r1 == r2 && i1 == i2 && spacingMatches else {
                return .contentChanged
            }
            return (c1 == c2 && q1 == q2) ? .identical : .proseMetadataOnly
        case (
            .codeBlock(let l1, let c1, let f1, let h1, let g1, let i1),
            .codeBlock(let l2, let c2, let f2, let h2, let g2, let i2)
        ):
            return (l1 == l2 && c1 == c2 && f1 == f2 && h1 == h2 && g1 == g2 && i1 == i2 && spacingMatches)
                ? .identical
                : .contentChanged
        case (.table(let t1), .table(let t2)):
            return (t1 == t2 && spacingMatches) ? .identical : .contentChanged
        default:
            return .contentChanged
        }
    }

    /// `current` with the finished message's content, keeping its copy button.
    static func reconciled(
        _ current: TranscriptItem, to expected: TranscriptItem, spacingAfter: CGFloat
    ) -> TranscriptItem {
        var payload = expected.payload
        if case .prose(let markdown, let definitions, let copyMarkdown, _, let indent, let quoteCopy) = payload,
           case .prose(_, _, _, let showsCopy, _, _) = current.payload
        {
            payload = .prose(
                markdown: markdown,
                referenceDefinitions: definitions,
                copyMarkdown: copyMarkdown,
                showCopyButton: showsCopy,
                indent: indent,
                quoteCopyText: quoteCopy)
        }
        return replacing(current, payload: payload, spacingAfter: spacingAfter)
    }

    /// A new revision of a message's row, in the place `current` has in the transcript.
    static func replacing(
        _ current: TranscriptItem, payload: TranscriptItem.Payload, spacingAfter: CGFloat
    ) -> TranscriptItem {
        TranscriptItem(
            id: current.id,
            payload: payload,
            spacingAfter: spacingAfter,
            revision: current.revision &+ 1,
            depth: current.depth,
            turnID: current.turnID)
    }
}
