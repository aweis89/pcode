import CoreGraphics
import Foundation

/// How rows are seen being written: which are still typing out, at what pace, and what each
/// frame shows of them.
///
/// The view says where rows are and what the reader can see, runs the display link, and draws
/// what comes back. The closures it passes in are called while the queue changes, so they
/// must not come back here.
final class TranscriptReveals {
    typealias Update = RevealQueue.StepUpdate
    typealias Entry = RevealQueue.Entry

    private var queue = RevealQueue()

    // MARK: Settings

    /// Reveal style matching pcode's `paced_scrollback` preference (`typed`, `rows`, `off`).
    var paceMode: StreamingPaceMode = StreamingPaceMode.loadDefaultFromPreferences()
    /// `1.0` live, `4.0` fast replay. The scroll glide keeps to it too.
    var speedMultiplier: CGFloat = 1.0

    /// How the edge of a reveal is drawn. Standalone views (tests) stay on `.feather`;
    /// `TranscriptScrollView` applies Settings.
    struct Look {
        var effect: RevealEffect = .feather
        var params = RevealEffectParams()
        /// Whether curtain reveals (diffs, code, tools, and all blocks in Rows pace) get the
        /// effect too.
        var appliesToBlocks = false

        /// Effect for curtain edges; rise never applies there (it would nudge a whole block).
        var blockEffect: RevealEffect { appliesToBlocks ? effect : .feather }
        fileprivate var settleWidth: CGFloat { RevealEffectRenderer.settleWidth(effect, params) }
    }

    /// How many times faster than a code block a picture or clip starts to uncover.
    static let mediaPace: CGFloat = 3

    var look = Look() {
        didSet {
            guard look.effect != oldValue.effect || look.params != oldValue.params else { return }
            queue.updateFeatherMargin(look.settleWidth)
            onLookChange?()
        }
    }
    /// Draw the rows on screen with the new `look`.
    var onLookChange: (() -> Void)?

    // MARK: What the reader can see

    /// Where a row is laid out, in document coordinates.
    struct RowSpan {
        let top: CGFloat
        let bottom: CGFloat
    }

    /// The part of the document in view. A row that isn't laid out (nil) has nothing to wait
    /// for, so it counts as in view and as passed.
    struct Window {
        let top: CGFloat
        let bottom: CGFloat

        /// Whether the row's top has come up past the bottom edge.
        func reaches(_ row: RowSpan?) -> Bool { row.map { $0.top < bottom - 2 } ?? true }
        func shows(_ row: RowSpan?) -> Bool { reaches(row) && (row.map { $0.bottom > top } ?? true) }
        func isPast(_ row: RowSpan?) -> Bool { row.map { $0.bottom <= top } ?? true }
    }

    // MARK: Rows typing out

    /// Whether any row is still to be shown in full.
    var isActive: Bool { !queue.isEmpty }
    var pendingCount: Int { queue.entries.count }

    /// How much of the row shows, for a view just mounted for it; nil once it is all there.
    func state(of rowID: String) -> Update? { queue.state(for: rowID) }

    func progress(of rowID: String) -> CGFloat? {
        queue.entries.first { $0.itemID == rowID }?.progress
    }

    /// A title over tool calls is a heading, not a growing paragraph.
    func typesThought(_ row: TranscriptItem) -> Bool {
        guard paceMode == .typed, case .thinking(let thought) = row.payload else { return false }
        return thought.isStreaming && thought.caption == nil && !thought.text.allSatisfy(\.isWhitespace)
    }

    /// Queue a row the reader is there to see arrive. False when rows appear at once.
    ///
    /// `isOpen` is for a row whose text is still being written. `alreadyShown` is how much of
    /// it the reader has seen (the length of its lines, or a curtain's height), which doesn't
    /// fade in again.
    func start(
        _ row: TranscriptItem, estimatedHeight: CGFloat, isOpen: Bool = false, alreadyShown: CGFloat? = nil
    ) -> Bool {
        let style: RevealQueue.Style
        let typingThought = typesThought(row)
        // It has no words to sweep, so a sweep would show it at once, ahead of the text above
        // it still typing out. A row still being written is never a picture yet.
        let isMedia = if !isOpen, case .prose(let markdown, let definitions, _, _, _, _) = row.payload {
            MarkdownImage.isOnlyMedia(markdown, referenceDefinitions: definitions)
        } else {
            false
        }
        switch paceMode {
        case .off:
            return false
        case .rows:
            style = .curtain
        case .typed:
            style = typingThought || (row.kind == .prose && !isMedia) ? .inkSweep : .curtain
        }
        queue.enqueue(
            itemID: row.id,
            style: style,
            targetExtent: style == .inkSweep
                ? max(120, CGFloat(row.plainText.count) * 7.5)
                : max(20, estimatedHeight),
            featherMargin: look.settleWidth,
            isOpen: isOpen || typingThought,
            progress: alreadyShown.map { style == .inkSweep ? $0 + look.settleWidth : $0 } ?? 0,
            pace: isMedia ? Self.mediaPace : 1)
        return true
    }

    /// The row was laid out: the length of its lines for a sweep, or its height for a curtain.
    func measured(_ rowID: String, extent: CGFloat) {
        queue.updateExtent(for: rowID, targetExtent: extent)
    }

    /// The row's text is all there: run on to the end at the usual pace.
    func textFinished(_ rowID: String) { queue.close(itemID: rowID) }

    /// Text stopped arriving for a row still being written (or `false`: there is more of it).
    /// Its soft edge moves off the last word instead of resting on it half faded.
    func textPaused(_ rowID: String, _ isPaused: Bool = true) { queue.setPaused(isPaused, itemID: rowID) }

    /// The row is gone, or is something else now.
    func forget(_ rowID: String) { queue.remove(itemID: rowID) }

    /// The same row under a new name: it keeps its turn and how much of it shows.
    func rename(_ rowID: String, to newID: String) { queue.rename(rowID, to: newID) }

    func rowsReplaced() { queue.reset() }

    // MARK: Showing rows at once

    /// Show the rows `matching` in full, returning what to clear on their views.
    func finish(where matching: (_ rowID: String) -> Bool = { _ in true }) -> [Update] {
        queue.completeEntries(where: matching)
    }

    // MARK: Frames

    struct Frame {
        /// Rows that went past the top before their turn (after Jump to bottom, say).
        let passed: [Update]
        let updates: [Update]
        /// False when the next row is out of sight, held at the fold or waiting for text.
        var madeProgress: Bool { !updates.isEmpty }
    }

    /// Uncover another `dt` seconds' worth. `cap` is how far a row may go while part of it is
    /// still below the window, in the entry's own units; nil when all of it is in view.
    func advance(
        by dt: TimeInterval, in window: Window, span: (_ rowID: String) -> RowSpan?, cap: (Entry) -> CGFloat?
    ) -> Frame {
        guard isActive else { return Frame(passed: [], updates: []) }
        let passed = queue.completeEntries { window.isPast(span($0)) }
        let updates = queue.step(
            dt: dt, speedMultiplier: speedMultiplier, isVisible: { window.reaches(span($0)) }, maxProgress: cap)
        return Frame(passed: passed, updates: updates)
    }

    struct Rest {
        let finished: [Update]
        /// The finished ones that should still have been moving: a bug worth logging.
        let stalled: [Entry]
    }

    /// No more frames are coming for now. A row in sight or partly shown is finished rather
    /// than left stranded behind its mask; one still out of sight waits.
    func rest(in window: Window, span: (_ rowID: String) -> RowSpan?, cap: (Entry) -> CGFloat?) -> Rest {
        var stalled: [Entry] = []
        let finished = queue.completeEntriesMatching { entry in
            // Nothing to reveal until more text arrives, which restarts the frames.
            if entry.isWaitingForText { return false }
            let isInSight = window.reaches(span(entry.itemID))
            guard entry.progress > 0 || isInSight else { return false }
            // Held at the fold is not a stall: everything on screen is revealed. With
            // no glide coming, the rest completes out of sight below the fold.
            let isHeldAtFold = cap(entry).map { entry.progress >= $0 - 0.01 } ?? false
            if isInSight, !isHeldAtFold { stalled.append(entry) }
            return true
        }
        return Rest(finished: finished, stalled: stalled)
    }

    /// Whether a waiting row has come into view, so frames are worth running again.
    func hasRow(in window: Window, span: (_ rowID: String) -> RowSpan?) -> Bool {
        queue.entries.contains { window.reaches(span($0.itemID)) }
    }
}
