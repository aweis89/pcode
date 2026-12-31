import Foundation

/// Everything `ToolGrouper.project` (plus event grouping) reads besides the rows.
struct ProjectionInputs {
    var groupTools: Bool
    var hideThinking: Bool = false
    var expandedGroupIDs: Set<String> = []
    var absorbPulses: [String: UInt64] = [:]
    var heldOpenIDs: Set<String> = []
    var demoteNotes: Bool = false
    var expandedNoteIDs: Set<String> = []
    var expansion: GroupExpansion = .init()
    var listedSectionIDs: Set<String> = []
    var openEventIDs: Set<String> = []
    var foldFinishedWork: Bool = false
    /// Finished turns left itemized for now, by `TurnWork.turnID`.
    var itemizedTurnIDs: Set<String> = []
    /// Seconds each turn took, by `TurnWork.turnID`.
    var turnElapsed: [String: Double] = [:]
    var foldSteps: Bool = false
    var closingThoughtID: String?
    var foldSections: Bool = false
    /// Sections over although no message follows them yet, and sections left itemized for
    /// now, both by `WorkSection.id(forFirstRowID:)`. Steps left itemized are held too, by
    /// their thought's ID.
    var closedSectionIDs: Set<String> = []
    var heldSectionIDs: Set<String> = []

    func project(_ rows: [TranscriptItem]) -> ToolGrouper.Projection {
        finishing(ToolGrouper.project(
            rawItems: rows,
            groupTools: groupTools,
            hideThinking: hideThinking,
            expandedGroupIDs: expandedGroupIDs,
            absorbPulses: absorbPulses,
            heldOpenIDs: heldOpenIDs,
            demoteNotes: demoteNotes,
            expandedNoteIDs: expandedNoteIDs,
            expansion: expansion,
            listedSectionIDs: listedSectionIDs))
    }

    /// The passes over whole projected rows, also run on a projection prepared off the main
    /// thread (`PreparedHistory`).
    func finishing(_ projection: ToolGrouper.Projection) -> ToolGrouper.Projection {
        var grouped = projection.groupingEvents(open: openEventIDs)
        if foldSteps {
            grouped = grouped.foldingEarlierSteps(
                held: heldSectionIDs, expanded: expandedGroupIDs, foldsTurns: foldFinishedWork,
                itemized: itemizedTurnIDs, closing: closingThoughtID)
        }
        if foldSections {
            grouped = grouped.foldingWorkSections(
                closed: closedSectionIDs, held: heldSectionIDs, expanded: expandedGroupIDs)
        }
        guard foldFinishedWork else { return grouped }
        return grouped.foldingFinishedTurns(
            itemized: itemizedTurnIDs, expanded: expandedGroupIDs, elapsed: turnElapsed)
    }
}

/// Projects rows so a change to the live turn costs about the turn, not the whole history.
///
/// Every projection pass treats a top-level main-turn prompt as a wall. Tool runs, delegate
/// chains, work-group folds, section stretches and event-card runs all end at a prompt row.
/// Narration resets at a turn boundary. A worker arrival never lands before its own tool.
/// So projecting `rows[..<b]` and `rows[b...]` apart and joining them gives the same result
/// as projecting `rows` whole, when `b` is such a prompt and these leaks are ruled out:
///
/// - a worker prompt before `b` anchored (`afterItemID`) to a row at or after `b`;
/// - a message ID with rows on both sides (narration numbers repeated chunks `#2`, `#3`);
/// - an ID-keyed input (expanded groups, held rows, pulses, ...) changing for a key the
///   cached prefix can see, or a whole-history input (`groupTools`, ...) changing at all.
///
/// The cached prefix is the projection of every row before the latest such prompt. A
/// projection reuses it when the caller vouches that those rows are unchanged
/// (`unchangedPrefixCount`); otherwise it starts over from the top. Anything unsure means
/// a full projection.
struct IncrementalProjector {
    private struct Prefix {
        /// Raw rows covered: `rows[..<rawCount]`; `rows[rawCount]` is a turn wall.
        var rawCount: Int
        var items: [TranscriptItem]
        var groupMap: [String: String]
        var narrationMap: [String: String]
        /// IDs any derived key relevant to the prefix is built from: raw row IDs, projected
        /// row IDs, group entry and step IDs and map entries.
        var baseIDs: Set<String>
        /// Message IDs of the prefix's assistant rows (`Narration.messageID(for:)`).
        var messageKeys: Set<String>
        /// `afterItemID` anchors in the prefix that name no prefix row. One showing up later
        /// would pull a worker arrival out of the prefix, so it voids the cache.
        var unresolvedAnchorIDs: Set<String>
        var inputs: ProjectionInputs
    }

    private var prefix: Prefix?

    /// How the last call ran, for tests and benchmarks.
    enum Path: Equatable { case full, incremental }
    private(set) var lastPath: Path = .full
    /// Raw rows the last call projected (the tail, or everything).
    private(set) var lastProjectedRowCount = 0
    /// Leading display rows copied verbatim from the previous projection's cached prefix.
    /// A newly cached segment was reprojected, so it doesn't count until the next call.
    private(set) var reusedItemCount = 0
    /// The last result was joined from a prefix and a tail (reused or just built).
    private(set) var lastJoined = false

    #if DEBUG
    /// Re-project every call in full and compare. Tests turn this on; the environment
    /// variable `PCODE_VERIFY_INCREMENTAL_PROJECTION=1` does too (a mismatch then traps).
    nonisolated(unsafe) static var verifiesAgainstFullProjection =
        ProcessInfo.processInfo.environment["PCODE_VERIFY_INCREMENTAL_PROJECTION"] == "1"
    /// `PCODE_DISABLE_INCREMENTAL_PROJECTION=1` projects everything in full, for benchmarks.
    static let isDisabled =
        ProcessInfo.processInfo.environment["PCODE_DISABLE_INCREMENTAL_PROJECTION"] == "1"
    /// Mismatches found while verifying, newest last.
    nonisolated(unsafe) static var mismatches: [String] = []

    static func recordMismatch(_ message: String) {
        mismatches.append(message)
        if ProcessInfo.processInfo.environment["PCODE_VERIFY_INCREMENTAL_PROJECTION"] == "1" {
            fatalError(message)
        }
    }
    #endif

    init() {}

    /// Forget the cached prefix.
    mutating func invalidate() {
        prefix = nil
    }

    /// Project `rows`. `unchangedPrefixCount` promises that `rows[..<unchangedPrefixCount]`
    /// are the very rows the previous call got, unmodified (0 when unknown).
    mutating func project(
        rows: [TranscriptItem],
        unchangedPrefixCount: Int,
        inputs: ProjectionInputs
    ) -> ToolGrouper.Projection {
        reusedItemCount = 0
        #if DEBUG
        if Self.isDisabled {
            lastPath = .full
            lastProjectedRowCount = rows.count
            return inputs.project(rows)
        }
        #endif
        let result = projectIncrementally(rows: rows, unchangedPrefixCount: unchangedPrefixCount, inputs: inputs)
        #if DEBUG
        if Self.verifiesAgainstFullProjection, lastJoined {
            let full = inputs.project(rows)
            if let difference = Self.difference(result, full) {
                Self.recordMismatch("incremental projection diverged: \(difference)")
                prefix = nil
                reusedItemCount = 0
                return full
            }
        }
        #endif
        return result
    }

    private mutating func projectIncrementally(
        rows: [TranscriptItem],
        unchangedPrefixCount: Int,
        inputs: ProjectionInputs
    ) -> ToolGrouper.Projection {
        if var cached = prefix {
            if cached.rawCount <= min(unchangedPrefixCount, rows.count),
               cached.rawCount < rows.count,
               Self.isWall(rows[cached.rawCount]),
               Self.inputsAgree(cached.inputs, inputs, baseIDs: cached.baseIDs)
            {
                cached.inputs = inputs
                prefix = cached
            } else {
                prefix = nil
            }
        }
        let reused = prefix?.items.count
        lastJoined = false

        let segmentCount = advancePrefix(rows: rows, inputs: inputs)

        guard let cached = prefix, cached.rawCount > 0 else {
            lastPath = .full
            lastProjectedRowCount = rows.count
            return inputs.project(rows)
        }

        let tailRows = Array(rows[cached.rawCount...])
        guard Self.tailIsIndependent(tailRows, of: cached) else {
            prefix = nil
            lastPath = .full
            lastProjectedRowCount = rows.count
            return inputs.project(rows)
        }

        let tail = inputs.project(tailRows)
        reusedItemCount = reused ?? 0
        lastPath = reused != nil ? .incremental : .full
        lastJoined = true
        lastProjectedRowCount = segmentCount + tailRows.count
        return Self.join(cached, tail)
    }

    /// Move the cached prefix up to the latest turn wall, projecting only the rows between.
    /// Returns how many rows it projected.
    @discardableResult
    private mutating func advancePrefix(rows: [TranscriptItem], inputs: ProjectionInputs) -> Int {
        let start = prefix?.rawCount ?? 0
        var wall = rows.count - 1
        while wall > start, !Self.isWall(rows[wall]) { wall -= 1 }
        guard wall > start else { return 0 }

        let segmentRows = Array(rows[start..<wall])
        var next = prefix ?? Prefix(
            rawCount: 0, items: [], groupMap: [:], narrationMap: [:],
            baseIDs: [], messageKeys: [], unresolvedAnchorIDs: [], inputs: inputs)

        if prefix != nil {
            guard Self.tailIsIndependent(segmentRows, of: next) else {
                prefix = nil
                return 0
            }
        }

        var segmentKeys = Set<String>()
        var segmentIDs = Set<String>()
        segmentIDs.reserveCapacity(segmentRows.count)
        for row in segmentRows {
            segmentIDs.insert(row.id)
            if let key = Narration.messageID(for: row) { segmentKeys.insert(key) }
        }
        var unresolved = Set<String>()
        for row in segmentRows {
            guard case .tool(let call, _) = row.payload, let anchor = call.workerPrompt?.afterItemID,
                  !segmentIDs.contains(anchor), !next.baseIDs.contains(anchor)
            else { continue }
            // Anchored past the wall: the arrival belongs after it, so this wall won't do.
            if rows[wall...].contains(where: { $0.id == anchor }) { return 0 }
            unresolved.insert(anchor)
        }

        let segment = inputs.project(segmentRows)
        prefix = nil  // Keep `next`'s buffers unique so appending doesn't copy the history.
        next.rawCount = wall
        next.items.append(contentsOf: segment.items)
        next.groupMap.merge(segment.groupIDByRawItemID) { _, new in new }
        next.narrationMap.merge(segment.narrationIDByRawItemID) { _, new in new }
        next.baseIDs.formUnion(segmentIDs)
        Self.collectBaseIDs(of: segment, into: &next.baseIDs)
        next.messageKeys.formUnion(segmentKeys)
        next.unresolvedAnchorIDs.formUnion(unresolved)
        next.inputs = inputs
        prefix = next
        return segmentRows.count
    }

    /// A row every projection pass ends a stretch at: a top-level main-turn prompt.
    static func isWall(_ row: TranscriptItem) -> Bool {
        row.depth == 0 && row.kind == .prompt && row.isMainTurnPrompt
    }

    /// Whether `rows` (projected after the prefix) can't reach back into it.
    private static func tailIsIndependent(_ rows: [TranscriptItem], of prefix: Prefix) -> Bool {
        let checkAnchors = !prefix.unresolvedAnchorIDs.isEmpty
        for row in rows {
            if let key = Narration.messageID(for: row), prefix.messageKeys.contains(key) { return false }
            if checkAnchors, prefix.unresolvedAnchorIDs.contains(row.id) { return false }
        }
        return true
    }

    private static func join(_ prefix: Prefix, _ tail: ToolGrouper.Projection) -> ToolGrouper.Projection {
        var groupMap = prefix.groupMap
        groupMap.merge(tail.groupIDByRawItemID) { _, new in new }
        var narrationMap = prefix.narrationMap
        narrationMap.merge(tail.narrationIDByRawItemID) { _, new in new }
        return ToolGrouper.Projection(
            items: prefix.items + tail.items,
            groupIDByRawItemID: groupMap,
            narrationIDByRawItemID: narrationMap)
    }

    private static func collectBaseIDs(of projection: ToolGrouper.Projection, into ids: inout Set<String>) {
        for item in projection.items {
            ids.insert(item.id)
            if case .toolGroup(let group) = item.payload {
                for entry in group.entries { ids.insert(entry.id) }
                for step in group.workSteps { ids.insert(step.id) }
            }
        }
        for (key, value) in projection.groupIDByRawItemID {
            ids.insert(key)
            ids.insert(value)
        }
        for (key, value) in projection.narrationIDByRawItemID {
            ids.insert(key)
            ids.insert(value)
        }
    }

    // MARK: Inputs

    /// Whether a projection of the prefix under `old` equals one under `new`. Whole-history
    /// settings must match; an ID-keyed input may differ only in keys the prefix can't see.
    private static func inputsAgree(
        _ old: ProjectionInputs, _ new: ProjectionInputs, baseIDs: Set<String>
    ) -> Bool {
        guard old.groupTools == new.groupTools,
              old.hideThinking == new.hideThinking,
              old.demoteNotes == new.demoteNotes,
              old.foldFinishedWork == new.foldFinishedWork,
              old.foldSteps == new.foldSteps,
              old.foldSections == new.foldSections,
              old.expansion.automatic == new.expansion.automatic
        else { return false }
        func agree(_ a: Set<String>, _ b: Set<String>) -> Bool {
            if a == b { return true }
            return a.symmetricDifference(b).allSatisfy { !mayConcern($0, baseIDs: baseIDs) }
        }
        if old.closingThoughtID != new.closingThoughtID,
           [old.closingThoughtID, new.closingThoughtID].compactMap({ $0 }).contains(where: baseIDs.contains) {
            return false
        }
        guard agree(old.expandedGroupIDs, new.expandedGroupIDs),
              agree(old.heldOpenIDs, new.heldOpenIDs),
              agree(old.expandedNoteIDs, new.expandedNoteIDs),
              agree(old.expansion.collapsed, new.expansion.collapsed),
              agree(old.listedSectionIDs, new.listedSectionIDs),
              agree(old.openEventIDs, new.openEventIDs),
              agree(old.itemizedTurnIDs, new.itemizedTurnIDs),
              agree(old.closedSectionIDs, new.closedSectionIDs),
              agree(old.heldSectionIDs, new.heldSectionIDs)
        else { return false }
        if old.turnElapsed != new.turnElapsed {
            for key in Set(old.turnElapsed.keys).union(new.turnElapsed.keys)
            where old.turnElapsed[key] != new.turnElapsed[key] && mayConcern(key, baseIDs: baseIDs) {
                return false
            }
        }
        if old.absorbPulses != new.absorbPulses {
            for key in Set(old.absorbPulses.keys).union(new.absorbPulses.keys)
            where old.absorbPulses[key] != new.absorbPulses[key] && mayConcern(key, baseIDs: baseIDs) {
                return false
            }
        }
        return true
    }

    /// Whether `key` may name something in the prefix. Every derived ID is a prefix such as
    /// `tool-group-`, `work-group-digest-` or `events-` on a row, entry or note ID (a note's
    /// repeat chunks add `#n`), so check the key and each tail of it after a `-` or `#`.
    /// A false positive only costs a full projection.
    static func mayConcern(_ key: String, baseIDs: Set<String>) -> Bool {
        if baseIDs.contains(key) { return true }
        for index in key.indices where key[index] == "-" || key[index] == "#" {
            if baseIDs.contains(String(key[key.index(after: index)...])) { return true }
            if key[index] == "#", mayConcern(String(key[..<index]), baseIDs: baseIDs) { return true }
        }
        return false
    }

    // MARK: Verification

    #if DEBUG
    /// A description of the first difference between two projections, or nil when equal.
    static func difference(_ a: ToolGrouper.Projection, _ b: ToolGrouper.Projection) -> String? {
        if a.items.count != b.items.count {
            return "row count \(a.items.count) vs \(b.items.count); "
                + "ids \(a.items.map(\.id).suffix(12)) vs \(b.items.map(\.id).suffix(12))"
        }
        // Reflect only a row that differs: describing every row held a core for minutes.
        for (index, (x, y)) in zip(a.items, b.items).enumerated() where x != y {
            return "row \(index) (\(x.id)): \(String(reflecting: x)) vs \(String(reflecting: y))"
        }
        if a.groupIDByRawItemID != b.groupIDByRawItemID {
            let keys = Set(a.groupIDByRawItemID.keys).union(b.groupIDByRawItemID.keys)
                .filter { a.groupIDByRawItemID[$0] != b.groupIDByRawItemID[$0] }
            return "group map differs at \(keys.sorted().prefix(8))"
        }
        if a.narrationIDByRawItemID != b.narrationIDByRawItemID {
            return "narration map differs"
        }
        return nil
    }
    #endif
}
