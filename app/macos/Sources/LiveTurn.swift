import CoreGraphics
import Foundation

/// The turn being written: whether one is open, the message in it, and the rows it starts and
/// ends with.
///
/// Knows nothing of the rows already there beyond the last one, passed in when a turn ends.
/// The view adds and changes the rows handed back.
final class LiveTurn {
    /// True from a turn's start until it finishes. Reveals and bottom glides are how the model
    /// is seen writing, so once it is false nothing starts one for content already there:
    /// played later (on scrolling down, or returning to the pane) they look like the model
    /// writing its answer again. A side turn ending under a main turn leaves it set.
    private(set) var isStreaming = false
    /// The turns `isStreaming` covers: the conversation's own, and a side question open on top
    /// of it. The reducer draws tool and thinking rows by `upsertItem`, so nothing would set
    /// the flag again if a side turn's end cleared it mid-turn.
    private var mainIsOpen = false
    private var sideIsOpen = false

    /// The message being written, from its first piece until it finishes.
    private(set) var message: LiveMessage?
    /// Shortest time between updates of the block still being written. Tests set 0.
    var minimumDraftInterval: TimeInterval = 0.05
    /// How long text can stop arriving before what there is of it is shown in full. Longer than
    /// the gaps between a model's words, and about when the edge has caught up with the last.
    static let textPause: TimeInterval = 0.25

    struct Answer {
        let messageID: String
        let lastRowID: String
        let markdown: String
    }

    /// The turn's latest message, which its end gives copy actions.
    private var answer: Answer?
    /// When the conversation's own turn started, if it was watched from there.
    private var startedAt: TimeInterval?
    /// The last row of a failed turn whose status badge its error note replaced, with the
    /// spacing it had before taking the turn's closing gap (`joinFailedTurn`).
    private var failedTail: (rowID: String, spacingAfter: CGFloat)?

    /// The gap that closes a turn that ended without an answer.
    static let endSpacing: CGFloat = 22
    /// The gap that closes a finished turn.
    static let answerSpacing: CGFloat = 28

    // MARK: Numbering

    /// Turns and unnamed messages so far, which their rows' IDs are made from.
    private(set) var turnCount = 0
    private(set) var messageCount = 0

    /// Number on after a history that was read elsewhere, so no ID comes up twice.
    func continueNumbering(turns: Int, messages: Int) {
        turnCount = max(turnCount, turns)
        messageCount = max(messageCount, messages)
    }

    // MARK: Starting

    /// Open a turn, returning its prompt's row. `startedAt` is nil for one not watched live.
    func begin(
        prompt: String, isSide: Bool, turnID: String?, isMainTurn: Bool, label: String, promptSource: String,
        startedAt: TimeInterval?
    ) -> TranscriptItem {
        let isMainTurn = isMainTurn && !isSide
        open(isSide: isSide)
        if isMainTurn { self.startedAt = startedAt }
        let label = !label.isEmpty
            ? label
            : (isSide ? "/btw" : TranscriptItem.promptLabel(forSource: promptSource))
        return TranscriptItem(
            id: "stream-turn-\(turnCount)-prompt",
            payload: .prompt(label: label, text: prompt, isSide: isSide),
            spacingAfter: 12,
            turnID: turnID,
            isMainTurnPrompt: isMainTurn,
            promptSource: promptSource)
    }

    /// Go on with the previous turn, returning the divider that marks it.
    func beginContinuation(
        kind: ContinuationKind, turnID: String?, startedAt: TimeInterval?
    ) -> TranscriptItem {
        open(isSide: false)
        self.startedAt = startedAt
        return TranscriptItem(
            id: "stream-turn-\(turnCount)-continuation",
            payload: .continuation(kind),
            spacingAfter: 10,
            turnID: turnID,
            isMainTurnPrompt: false)
    }

    /// The conversation's own turn just began, though its prompt was not drawn as new (it was
    /// on screen already): time it from here.
    func timeMainTurn(from start: TimeInterval) {
        if mainIsOpen, startedAt == nil { startedAt = start }
    }

    private func open(isSide: Bool) {
        isStreaming = true
        if isSide { sideIsOpen = true } else { mainIsOpen = true }
        answer = nil
        turnCount += 1
        failedTail = nil
    }

    // MARK: Output

    /// The model is writing, whether or not its turn's start was seen.
    func outputArrived() { isStreaming = true }

    func beginMessage(id: String) {
        isStreaming = true
        message = LiveMessage(id: id)
    }

    /// The message the next piece of text belongs to, started if there is none.
    func currentMessage() -> LiveMessage {
        isStreaming = true
        if let message { return message }
        messageCount += 1
        let started = LiveMessage(id: "stream-msg-\(messageCount)")
        message = started
        return started
    }

    /// The message is over. `answer` is nil if it came to nothing.
    func messageFinished(_ answer: Answer?) {
        if let answer { self.answer = answer }
        message = nil
    }

    func toolRow(for call: PeekToolCall, rowCount: Int) -> TranscriptItem {
        TranscriptItem(
            id: "stream-turn-\(turnCount)-tool-\(call.id)-\(rowCount)",
            payload: .tool(call, isExpanded: false),
            spacingAfter: 4)
    }

    // MARK: Ending

    /// What the end of a turn adds to its last row.
    enum Ending {
        case nothing
        /// Say how it ended in a row of its own.
        case badge(TranscriptItem)
        /// An error note already says so: it takes the closing gap (`endSpacing`).
        case gapBelowError
        /// The last row, the end of the answer, gets this payload with its copy button.
        case copyButton(TranscriptItem.Payload)
        /// An answer ending in code, a table or a quote has its copy button in a row below.
        case copyRow(TranscriptItem)
        /// The closing gap (`answerSpacing`) and no more.
        case gap
    }

    /// How the turn ends below `lastRow`. Its closing rows still arrive as part of it:
    /// `close` once they are in.
    func ending(
        status: PeekTurn.Status, suppressStatusBadge: Bool, lastRow: TranscriptItem?, rowCount: Int
    ) -> Ending {
        let answer = answer
        self.answer = nil
        guard status == .complete else {
            guard suppressStatusBadge else {
                return .badge(TranscriptItem(
                    id: "stream-turn-\(turnCount)-status-\(rowCount)",
                    payload: .status(status),
                    spacingAfter: Self.endSpacing))
            }
            guard let lastRow else { return .nothing }
            failedTail = (lastRow.id, lastRow.spacingAfter)
            return .gapBelowError
        }
        guard let lastRow else { return .nothing }
        guard let answer, lastRow.id == answer.lastRowID else { return .gap }
        if case .prose(let markdown, let definitions, let copyMarkdown, _, let indent, nil) = lastRow.payload,
           indent.quoteDepth == 0
        {
            return .copyButton(.prose(
                markdown: markdown,
                referenceDefinitions: definitions,
                copyMarkdown: copyMarkdown ?? answer.markdown,
                showCopyButton: true,
                indent: indent,
                quoteCopyText: nil))
        }
        return .copyRow(TranscriptItem(
            id: "\(answer.messageID)-actions",
            payload: .answerActions(copyMarkdown: answer.markdown),
            spacingAfter: Self.answerSpacing))
    }

    struct Closed {
        /// A side question's turn: the conversation's own may still be running.
        let wasSide: Bool
        let startedAt: TimeInterval?
    }

    /// The turn is over and its closing rows are in.
    func close() -> Closed {
        let wasSide = sideIsOpen
        if wasSide { sideIsOpen = false } else { mainIsOpen = false }
        isStreaming = mainIsOpen
        guard !wasSide else { return Closed(wasSide: true, startedAt: nil) }
        defer { startedAt = nil }
        return Closed(wasSide: false, startedAt: startedAt)
    }

    /// A note about to be added straight below a failed turn joins it: `tailSpacing` goes back
    /// to the turn's last row, and `note` carries the closing gap from there on.
    func joinFailedTurn(
        _ note: TranscriptItem, below lastRowID: String?
    ) -> (tailSpacing: CGFloat, note: TranscriptItem)? {
        guard let tail = failedTail, tail.rowID == lastRowID else { return nil }
        failedTail = (note.id, note.spacingAfter)
        return (tail.spacingAfter, note.withSpacingAfter(Self.endSpacing))
    }

    /// Every row was replaced: no turn is open any more. Numbering goes on.
    func rowsReplaced() {
        message = nil
        answer = nil
        failedTail = nil
        startedAt = nil
        isStreaming = false
        mainIsOpen = false
        sideIsOpen = false
    }
}
