import CoreGraphics

/// The row a scrolled-up reader stays on while the rows around it change.
struct PCodeTranscriptAnchor: Equatable {
    /// The row's ID after the change.
    let id: String
    /// How far below the row's top the viewport starts.
    let offsetFromTop: CGFloat
    /// The scroll origin before the change.
    let viewportTop: CGFloat
}

/// Picks that row, skipping rows the change removes (hidden thinking, newly grouped tools) so
/// the viewport stays anchored on surviving content.
struct PCodeTranscriptAnchorSearch {
    /// The rows on display after the change.
    let newIDs: Set<String>
    let groupIDByRawItemID: [String: String]
    let narrationIDByRawItemID: [String: String]
    /// `narrationIDByRawItemID` before the change.
    let oldNarrationIDByRawItemID: [String: String]
    let rawItems: [PCodeTranscriptItem]
    /// The first surviving message row of each old note, built when a note first needs it.
    private var rawIDByOldNoteID: [String: String]?

    init(
        newIDs: Set<String>,
        groupIDByRawItemID: [String: String],
        narrationIDByRawItemID: [String: String],
        oldNarrationIDByRawItemID: [String: String],
        rawItems: [PCodeTranscriptItem]
    ) {
        self.newIDs = newIDs
        self.groupIDByRawItemID = groupIDByRawItemID
        self.narrationIDByRawItemID = narrationIDByRawItemID
        self.oldNarrationIDByRawItemID = oldNarrationIDByRawItemID
        self.rawItems = rawItems
    }

    /// `oldItems` and `entries` are the rows and their layout before the change, `visible` the
    /// rows on screen. With `answerTextFrom`, answer text on screen at or below that row wins
    /// over whatever row is topmost.
    mutating func anchor(
        in oldItems: [PCodeTranscriptItem],
        entries: [PCodeTranscriptLayoutEngine.Entry],
        visible: Range<Int>,
        viewportTop: CGFloat,
        answerTextFrom: Int?
    ) -> PCodeTranscriptAnchor? {
        if let answerTextFrom {
            for idx in visible where idx >= answerTextFrom && oldItems.indices.contains(idx) {
                if oldItems[idx].kind.isAnswerText, let id = survivingID(for: oldItems[idx]) {
                    return PCodeTranscriptAnchor(
                        id: id, offsetFromTop: viewportTop - entries[idx].yOffset, viewportTop: viewportTop)
                }
            }
        }
        for idx in visible where oldItems.indices.contains(idx) {
            if let id = survivingID(for: oldItems[idx]) {
                return PCodeTranscriptAnchor(
                    id: id, offsetFromTop: viewportTop - entries[idx].yOffset, viewportTop: viewportTop)
            }
        }
        // Nothing on screen survives: land on the nearest row below, else the nearest above.
        for idx in visible.upperBound..<oldItems.count {
            if let id = survivingID(for: oldItems[idx]) {
                return PCodeTranscriptAnchor(id: id, offsetFromTop: 0, viewportTop: viewportTop)
            }
        }
        for idx in stride(from: min(visible.lowerBound, oldItems.count) - 1, through: 0, by: -1) {
            if let id = survivingID(for: oldItems[idx]) {
                return PCodeTranscriptAnchor(id: id, offsetFromTop: 0, viewportTop: viewportTop)
            }
        }
        return nil
    }

    /// The row showing `oldItem` after the change: itself, the group or note it joined, or the
    /// first row it stood for.
    mutating func survivingID(for oldItem: PCodeTranscriptItem) -> String? {
        if newIDs.contains(oldItem.id) { return oldItem.id }
        if let groupedID = groupIDByRawItemID[oldItem.id], newIDs.contains(groupedID) {
            return groupedID
        }
        if let noteID = narrationIDByRawItemID[oldItem.id], newIDs.contains(noteID) {
            return noteID
        }
        if case .toolGroup(let group) = oldItem.payload {
            if group.isWorkGroup {
                for step in group.workSteps {
                    let childID = step.id
                    if newIDs.contains(childID) { return childID }
                    if let mappedGroupID = groupIDByRawItemID[childID], newIDs.contains(mappedGroupID) {
                        return mappedGroupID
                    }
                    if case .note(let noteID, _, _) = step, let rawID = firstSurvivingRawID(ofNote: noteID) {
                        return rawID
                    }
                }
            }
            for entry in group.entries where newIDs.contains(entry.id) {
                return entry.id
            }
            for entry in group.entries {
                if let mergedGroupID = groupIDByRawItemID[entry.id], newIDs.contains(mergedGroupID) {
                    return mergedGroupID
                }
            }
        }
        if case .narration = oldItem.payload {
            return firstSurvivingRawID(ofNote: oldItem.id)
        }
        return nil
    }

    private mutating func firstSurvivingRawID(ofNote noteID: String) -> String? {
        if let rawIDByOldNoteID { return rawIDByOldNoteID[noteID] }
        var built: [String: String] = [:]
        for raw in rawItems {
            if let mapped = oldNarrationIDByRawItemID[raw.id], built[mapped] == nil, newIDs.contains(raw.id) {
                built[mapped] = raw.id
            }
        }
        rawIDByOldNoteID = built
        return built[noteID]
    }
}

extension PCodeTranscriptItem.Kind {
    /// Row kinds that make up an answer the reader may be reading.
    var isAnswerText: Bool {
        switch self {
        case .prose, .codeBlock, .table, .narration: return true
        default: return false
        }
    }
}
