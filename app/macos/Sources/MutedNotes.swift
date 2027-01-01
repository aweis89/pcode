import AppKit

/// Short messages on the way to an answer are drawn in the secondary colour, so the answer
/// stands out. Only the colour differs: a note keeps its place, its height and its whole text,
/// so judging one wrongly makes it dimmer and nothing more.
///
/// The phone's transcript follows the same rule (`mobile_transcript.Transcript`), and both are
/// held to `tests/data/muted_notes.json`.
extension Narration {
    /// From this size up (in UTF-8 bytes) a message is worth reading whatever follows it.
    static let noteLimit = 600

    /// Whether the message the row at `index` belongs to is a note: short prose the model went
    /// on from, with another message or, while the turn runs, a call. Not one the user replied
    /// to, nor the reply to what they said mid-turn, nor what leads up to a question.
    static func isNote(at index: Int, in items: [TranscriptItem], isRunning: Bool) -> Bool {
        guard items.indices.contains(index), let key = messageID(for: items[index]), !isToUser(messageID: key)
        else { return false }
        // Out from the row, so a long answer is told after a few paragraphs: this is asked of
        // every row in view on each scrolled frame.
        var size = 0
        func isShortProse(_ row: TranscriptItem) -> Bool {
            switch row.payload {
            case .prose(let markdown, _, _, _, _, _): size += markdown.utf8.count
            case .answerActions: break
            default: return false
            }
            return size < noteLimit
        }
        var start = index, end = index + 1
        guard isShortProse(items[index]) else { return false }
        while start > 0, messageID(for: items[start - 1]) == key {
            start -= 1
            guard isShortProse(items[start]) else { return false }
        }
        while end < items.count, messageID(for: items[end]) == key {
            guard isShortProse(items[end]) else { return false }
            end += 1
        }
        return isFollowedByWork(items[end...], isRunning: isRunning) && !repliesToUser(items[..<start])
    }

    /// A call alone doesn't make the last thing a turn said a note: it can be stopped there.
    private static func isFollowedByWork(_ rows: ArraySlice<TranscriptItem>, isRunning: Bool) -> Bool {
        var called = false
        for row in rows where row.depth == 0 {
            if messageID(for: row) != nil { return true }
            if ToolGrouper.Projection.startsSegment(row) { return false }
            if called { continue }
            if !row.inlineQuestions.isEmpty { return false }
            if isToolLike(row) || row.hasWorkerPrompt { called = true }
            if isSteeringPrompt(row), isFromUser(row) { return false }
        }
        return called && isRunning
    }

    /// Nothing the model did lies between what the user said mid-turn and the end of `rows`.
    private static func repliesToUser(_ rows: ArraySlice<TranscriptItem>) -> Bool {
        for row in rows.reversed() where row.depth == 0 {
            if messageID(for: row) != nil || isToolLike(row) || ToolGrouper.Projection.startsSegment(row) {
                return false
            }
            if isSteeringPrompt(row), isFromUser(row) { return true }
        }
        return false
    }

    /// Not a worker exchange (a call drawn as a prompt) nor one of pcode's own notices.
    private static func isFromUser(_ row: TranscriptItem) -> Bool {
        !row.hasWorkerPrompt && !ConversationTree.isAutomatic(source: row.promptSource) && !isRoutineEvent(row)
    }
}

extension TranscriptDocumentView {
    /// Whether the row at `index` is drawn as part of a note.
    func mutesRow(at index: Int) -> Bool {
        items[index].kind == .prose && !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            && Narration.isNote(at: index, in: items, isRunning: liveTurn.isStreaming)
    }

    /// A note's text in the secondary ink, as tall as it was; nil for any other row.
    func mutedText(at index: Int) -> NSAttributedString? {
        guard mutesRow(at: index), case .prose(let markdown, let definitions, _, _, let indent, _) = items[index].payload
        else { return nil }
        return TranscriptMarkdown.attributedString(
            forProse: markdown, referenceDefinitions: definitions, indent: indent, typography: typography,
            theme: ThinkingCardView.mutedTheme(theme))
    }
}
