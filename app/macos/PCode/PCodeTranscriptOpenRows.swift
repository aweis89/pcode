/// The rows on display inside groups the reader has open, so that a group splitting in two
/// (Thinking shown again) can keep both halves open.
struct PCodeTranscriptOpenRows {
    /// Rows listed under an expanded top-level group.
    private var listedIDs: Set<String> = []
    /// Calls inside a tool group that is itself listed under an expanded work group.
    private var nestedEntryIDs: Set<String> = []

    var isEmpty: Bool { listedIDs.isEmpty }

    init(in items: [PCodeTranscriptItem]) {
        var expandedTopGroupIsWorkGroup: Bool?
        for item in items {
            if item.depth == 0 {
                if case .toolGroup(let payload) = item.payload, payload.isExpanded {
                    expandedTopGroupIsWorkGroup = payload.isWorkGroup
                } else {
                    expandedTopGroupIsWorkGroup = nil
                }
            } else if let isWorkGroup = expandedTopGroupIsWorkGroup {
                listedIDs.insert(item.id)
                if isWorkGroup, case .toolGroup(let inner) = item.payload {
                    for entry in inner.entries {
                        nestedEntryIDs.insert(entry.id)
                    }
                }
            }
        }
    }

    /// Whether `group` takes in any of these rows, which would vanish if it started closed.
    func isAnyInside(_ group: PCodeToolGroupPayload) -> Bool {
        guard group.isWorkGroup else {
            // Covers `isEditSection`, `isCommandSection`, and plain tool groups
            // whose entries were visibly mounted under an expanded group.
            return group.entries.contains { listedIDs.contains($0.id) }
        }
        return group.workSteps.contains { step in
            switch step {
            case .note(let id, _, _), .toolGroup(let id, _, _, _, _):
                return listedIDs.contains(id)
            case .entry(let entry):
                return listedIDs.contains(entry.id) || nestedEntryIDs.contains(entry.id)
            case .marker:
                return false
            }
        } || group.entries.contains {
            listedIDs.contains($0.id) || nestedEntryIDs.contains($0.id)
        }
    }
}
