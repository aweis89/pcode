import CoreGraphics
import Foundation
import QuartzCore

/// The assistant message being written: what of it has settled into rows, and the draft row
/// for the block still open.
///
/// Decides on Markdown alone. The view appends and replaces the rows handed back, and
/// schedules the draft's timer.
final class PCodeLiveMessage {
    let id: String
    private let settler = PCodeMarkdownSettler()
    /// Rows handed out for settled blocks. The draft's row takes the next index, so settling
    /// its block updates it in place.
    private var settledCount = 0
    private var codeGroups = PCodeMessageRows.CodeGroups()
    private var draft: Draft?
    private var isDraftWaiting = false
    private let clock: () -> TimeInterval

    /// What the row for the block still being written shows.
    private struct Draft {
        let markdown: String
        let shownAt: TimeInterval
    }

    init(id: String, clock: @escaping () -> TimeInterval = CACurrentMediaTime) {
        self.id = id
        self.clock = clock
    }

    // MARK: Text arriving

    /// Take in a piece of the message, returning the blocks it completed for `settle`.
    func append(_ delta: String) -> [PCodeMarkdownBlock] { settler.append(delta) }

    struct Settled {
        /// The gap a heading wants above it, for the row already there.
        var gapAbove: (rowID: String, spacing: CGFloat)?
        /// The draft's row with its finished block.
        var draftedRow: PCodeTranscriptItem?
        var newRows: [PCodeTranscriptItem] = []
        /// How many of `newRows`, from the first, the reader has already read in the draft.
        var shownCount = 0
    }

    /// Turn finished blocks into rows. Rows above must have their final height first: see
    /// `settleRowsAbove` in the view.
    func settle(_ blocks: [PCodeMarkdownBlock]) -> Settled {
        var settled = Settled()
        settled.newRows.reserveCapacity(blocks.count)
        let draftIndex = draft == nil ? nil : settledCount
        // A list with code inside settles as several rows: the words already read in the
        // draft move into them as they are rather than typing out again.
        settled.shownCount = max(0, PCodeMarkdownDraft.countShown(of: blocks, draft: draft?.markdown) - 1)
        draft = nil
        isDraftWaiting = false

        for block in blocks {
            let index = settledCount
            settledCount += 1
            // Mirrors `flatten`: a heading pulls the previous row of the message further away.
            // Only rows below that row (the heading itself) move, so settled text never jumps.
            if index > 0, let before = PCodeTranscriptMarkdown.rowSpacingBefore(block) {
                if let previous = settled.newRows.last {
                    settled.newRows[settled.newRows.count - 1] =
                        previous.withSpacingAfter(max(previous.spacingAfter, before))
                } else if let drafted = settled.draftedRow {
                    settled.draftedRow = drafted.withSpacingAfter(max(drafted.spacingAfter, before))
                } else {
                    settled.gapAbove = (PCodeMessageRows.rowID(messageID: id, blockIndex: index - 1), before)
                }
            }
            let row = PCodeMessageRows.row(
                for: block, messageID: id, blockIndex: index, copyMarkdown: nil, codeGroups: &codeGroups)
            if index == draftIndex {
                settled.draftedRow = row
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
        case newRow(PCodeTranscriptItem)
        case grown(PCodeTranscriptItem)
    }

    /// Show what is certain of the block still being written, so a long paragraph or list
    /// types out as the model writes it instead of appearing once it is finished.
    func updateDraft(minimumInterval: TimeInterval) -> DraftUpdate {
        guard !isDraftWaiting, !settler.isInsideFence else { return .unchanged }
        // Each update lays the whole row out again: space them further apart as it grows. A new
        // row never waits: callers place rows below the answer as soon as its text is fed.
        let shownBytes = draft?.markdown.utf8.count ?? 0
        if let draft, minimumInterval > 0 {
            let interval = max(minimumInterval, Double(shownBytes) / 40_000)
            let wait = draft.shownAt + interval - clock()
            if wait > 0 {
                isDraftWaiting = true
                return .waiting(DraftTimer(blockIndex: settledCount, messageID: id, delay: wait))
            }
        }
        // Never take back text already on screen.
        guard let markdown = PCodeMarkdownDraft.stablePrefix(of: settler.unsettledTail),
              markdown.utf8.count > shownBytes
        else { return .unchanged }
        let isNew = draft == nil
        draft = Draft(markdown: markdown, shownAt: clock())
        let row = PCodeMessageRows.row(
            for: .prose(markdown: markdown, referenceDefinitions: ""),
            messageID: id, blockIndex: settledCount, copyMarkdown: nil, codeGroups: &codeGroups)
        return isNew ? .newRow(row) : .grown(row)
    }

    /// The row showing the block still being written, if any of it shows yet.
    var draftRowID: String? {
        draft == nil ? nil : PCodeMessageRows.rowID(messageID: id, blockIndex: settledCount)
    }

    /// Text has stopped arriving: the draft's row with its last word, which `updateDraft` holds
    /// back in case more of it is coming. Nil if that adds nothing. Never starts a row: callers
    /// place rows below the answer only when they feed it text.
    func pausedDraft() -> PCodeTranscriptItem? {
        guard let shown = draft, !settler.isInsideFence,
              let markdown = PCodeMarkdownDraft.pausedPrefix(of: settler.unsettledTail),
              markdown.utf8.count > shown.markdown.utf8.count
        else { return nil }
        draft = Draft(markdown: markdown, shownAt: clock())
        return PCodeMessageRows.row(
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
    func finish() -> [PCodeMarkdownBlock] { settler.finish() }

    struct Final {
        /// What the turn's end offers to copy; nil if no row came of the text.
        let answer: PCodeLiveTurn.Answer?
        /// Every row of the message as the complete document reads, which the rows on
        /// display are brought in line with.
        let rows: [PCodeTranscriptItem]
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
        if draft != nil {
            draft = nil
            settledCount += 1
        }
        let markdown = settler.fullMarkdown
        guard !markdown.isEmpty else { return nil }
        let rows = PCodeMessageRows.rows(from: settler.lastParsedBlocks, messageID: id, copyMarkdown: markdown)
        assert(rows.count <= settledCount, "expected finish() to have returned all remaining blocks")
        let extra = rows.count < settledCount
            ? (rows.count..<settledCount).reversed().map { PCodeMessageRows.rowID(messageID: id, blockIndex: $0) }
            : []
        let answer = rows.last.map { PCodeLiveTurn.Answer(messageID: id, lastRowID: $0.id, markdown: markdown) }
        return Final(answer: answer, rows: rows, extraRowIDs: extra)
    }
}

/// The transcript rows of an assistant message, one per Markdown block.
enum PCodeMessageRows {
    /// Ties the chunks of a long code block together.
    struct CodeGroups {
        fileprivate var count = 0
        fileprivate var openID: String?
    }

    static func rowID(messageID: String, blockIndex: Int) -> String {
        "\(messageID)-b\(blockIndex)"
    }

    static func rows(
        from blocks: [PCodeMarkdownBlock],
        messageID: String,
        copyMarkdown: String
    ) -> [PCodeTranscriptItem] {
        var result: [PCodeTranscriptItem] = []
        result.reserveCapacity(blocks.count)
        var codeGroups = CodeGroups()
        for (blockIndex, block) in blocks.enumerated() {
            if blockIndex > 0, let before = PCodeTranscriptMarkdown.rowSpacingBefore(block) {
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
        for block: PCodeMarkdownBlock,
        messageID: String,
        blockIndex: Int,
        copyMarkdown: String?,
        codeGroups: inout CodeGroups
    ) -> PCodeTranscriptItem {
        let itemID = rowID(messageID: messageID, blockIndex: blockIndex)
        switch block {
        case .prose(let proseMD, let refDefs, let indent, let quoteCopyText):
            codeGroups.openID = nil
            return PCodeTranscriptItem(
                id: itemID,
                payload: .prose(
                    markdown: proseMD,
                    referenceDefinitions: refDefs,
                    copyMarkdown: copyMarkdown,
                    indent: indent,
                    quoteCopyText: quoteCopyText),
                spacingAfter: PCodeTranscriptMarkdown.rowSpacingAfter(block))
        case .codeBlock(let lang, let code, let fullCode, let chunkIdx, let totalChunks, let indent):
            if chunkIdx == 0 {
                codeGroups.openID = "\(messageID)-code-\(codeGroups.count)"
                codeGroups.count += 1
            }
            let isLastChunk = (chunkIdx == totalChunks - 1)
            return PCodeTranscriptItem(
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
            return PCodeTranscriptItem(
                id: itemID,
                payload: .table(table),
                spacingAfter: 10)
        }
    }

    // MARK: Bringing a streamed row in line with the finished message

    enum Difference {
        case identical
        /// Only what copying gives, which isn't drawn.
        case proseMetadataOnly
        case contentChanged
    }

    static func difference(from existing: PCodeTranscriptItem, to expected: PCodeTranscriptItem) -> Difference {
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
        _ current: PCodeTranscriptItem, to expected: PCodeTranscriptItem, spacingAfter: CGFloat
    ) -> PCodeTranscriptItem {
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
        _ current: PCodeTranscriptItem, payload: PCodeTranscriptItem.Payload, spacingAfter: CGFloat
    ) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: current.id,
            payload: payload,
            spacingAfter: spacingAfter,
            revision: current.revision &+ 1,
            depth: current.depth,
            turnID: current.turnID)
    }
}
