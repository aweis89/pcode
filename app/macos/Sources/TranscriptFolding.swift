import CoreGraphics
import Foundation

/// Which finished work is open, held open or folded: what the reader opened and closed
/// themselves, and which `Commands` sections, sections of a turn and finished turns have to
/// wait before they fold.
///
/// Decides from a `FoldContext` alone. The view runs the projection, and applies and
/// animates what comes out; how long a single settled card waits is `CardHolds`.
final class TranscriptFolding {
    /// Which finished turns and sections on display a projection may fold.
    enum TurnFolds: Equatable {
        case none, clearOfReader
        /// A message is about to land below everything: sections may fold in place, this one
        /// included although no message follows it yet.
        case endOfSection(String)
        /// The reader just asked for folding (the setting).
        case all
    }

    var closingThoughtID: String?
    private var expandedGroupIDs: Set<String> = []
    private var collapsedGroupIDs: Set<String> = []
    /// `.narration` row IDs the user expanded back into the message's own rows.
    private var expandedNoteIDs: Set<String> = []
    /// Thoughts the reader folded or unfolded, against `TranscriptPreferences.foldThoughts`.
    private(set) var toggledThoughtIDs: Set<String> = []
    /// Only deliberate opens block later folds after the reader scrolls away.
    private var readerOpenedThoughts: Set<String> = []
    /// Event cards the reader switched from how they start.
    private(set) var toggledEventIDs: Set<String> = []
    /// Quote indices the reader expanded in each prompt row.
    private var expandedPromptQuotes: [String: Set<Int>] = [:]
    /// Diffs the reader opened or closed, as opposed to live edits that opened themselves.
    private var readerToggledDiffIDs: Set<String> = []
    /// Counts up for a group each time a card visibly folds into it.
    private var absorbPulses: [String: UInt64] = [:]
    /// `Commands` sections kept as a list though they are over
    /// `ToolGrouper.sectionListLimit` (see `projectHoldingCommandSections`).
    private var listedSectionIDs: Set<String> = []
    /// Settled commands kept below their stretch's rollup rather than joining its folded
    /// `Commands` section (see `projectHoldingCommandSections`).
    private var tailHeldCommandIDs: Set<String> = []
    /// Finished turns kept itemized because folding them would take rows from under the
    /// reader, and the rows each fold would take (see `projectHoldingTurnFolds`).
    private var itemizedTurnRows: [String: [String]] = [:]
    /// Sections kept itemized for the same reason, and the rows each fold would take.
    private var heldSectionRows: [String: [String]] = [:]
    private var isCheckScheduled = false
    /// Seconds each turn took, by `TurnWork.turnID`. Outlives `reset`: history brings its
    /// times along before its rows.
    var turnElapsed: [String: Double] = [:]

    /// Forget everything about the rows shown so far, the reader's choices included.
    func reset() {
        closingThoughtID = nil
        expandedGroupIDs.removeAll(keepingCapacity: false)
        collapsedGroupIDs.removeAll(keepingCapacity: false)
        expandedNoteIDs.removeAll(keepingCapacity: false)
        toggledEventIDs.removeAll()
        forgetToggledThoughts()
        expandedPromptQuotes.removeAll()
        absorbPulses.removeAll(keepingCapacity: false)
        listedSectionIDs.removeAll(keepingCapacity: false)
        tailHeldCommandIDs.removeAll(keepingCapacity: false)
        itemizedTurnRows.removeAll(keepingCapacity: false)
        heldSectionRows.removeAll(keepingCapacity: false)
        readerToggledDiffIDs.removeAll(keepingCapacity: false)
    }

    // MARK: What the reader opened and closed

    func isGroupOpen(_ id: String) -> Bool { expandedGroupIDs.contains(id) }

    func openGroup(_ id: String) {
        collapsedGroupIDs.remove(id)
        expandedGroupIDs.insert(id)
    }

    func closeGroup(_ id: String) {
        expandedGroupIDs.remove(id)
        collapsedGroupIDs.insert(id)
    }

    /// Open a group to show a row inside it. Unlike `openGroup`, one the reader closed still
    /// counts as closed by them.
    func revealGroup(_ id: String) { expandedGroupIDs.insert(id) }

    func openNote(_ id: String) { expandedNoteIDs.insert(id) }

    func closeNote(_ id: String) { expandedNoteIDs.remove(id) }

    func toggleThought(_ id: String, byReader: Bool = true) {
        if !toggledThoughtIDs.insert(id).inserted {
            toggledThoughtIDs.remove(id)
            readerOpenedThoughts.remove(id)
        } else if byReader {
            readerOpenedThoughts.insert(id)
        }
    }

    /// The setting changed: every thought follows it again.
    func forgetToggledThoughts() {
        toggledThoughtIDs.removeAll()
        readerOpenedThoughts.removeAll()
    }

    func isEventToggled(_ id: String) -> Bool { toggledEventIDs.contains(id) }

    func toggleEvent(_ id: String) {
        if !toggledEventIDs.insert(id).inserted { toggledEventIDs.remove(id) }
    }

    func expandedQuotes(for id: String) -> Set<Int> { expandedPromptQuotes[id] ?? [] }

    @discardableResult
    func togglePromptQuote(_ quoteIndex: Int, in id: String) -> Bool {
        var set = expandedPromptQuotes[id] ?? []
        let nowExpanded = set.insert(quoteIndex).inserted
        if !nowExpanded { set.remove(quoteIndex) }
        if set.isEmpty {
            expandedPromptQuotes.removeValue(forKey: id)
        } else {
            expandedPromptQuotes[id] = set
        }
        return nowExpanded
    }

    func readerToggledDiff(_ id: String) { readerToggledDiffIDs.insert(id) }

    /// The diff's row goes on under another ID.
    func renameDiff(_ oldID: String, to newID: String) {
        if readerToggledDiffIDs.remove(oldID) != nil { readerToggledDiffIDs.insert(newID) }
    }

    /// Whether the reader opened the displayed row at `index` or has text in it selected.
    private func isRowInUse(at index: Int, in context: FoldContext) -> Bool {
        var item = context.rows[index]
        if context.settings.foldsThoughts && readerOpenedThoughts.contains(item.id) { return true }
        if expandedGroupIDs.contains(item.id) || expandedNoteIDs.contains(item.id) { return true }
        // A live edit opens by itself (`opensLiveEdit`), so open says nothing about the reader.
        if case .diff(let diff, true) = item.payload, !readerToggledDiffIDs.contains(item.id) {
            item = item.withPayload(.diff(diff, isExpanded: false))
        }
        return context.isInUse(item)
    }

    /// Which currently expanded group (`tool-group-...` or `work-group-...`), if any, keeps
    /// the row at `rawIndex` visibly mounted at `depth > 0` when settled, so live settling
    /// keeps the row in place instead of holding/folding.
    func groupShowingRow(at rawIndex: Int, in context: FoldContext) -> String? {
        let rawItems = context.runs.rows
        guard rawItems.indices.contains(rawIndex), !expandedGroupIDs.isEmpty else { return nil }
        let item = rawItems[rawIndex]
        // Match `ToolGrouper.canGroup(at:)`: a parent heading nested children never joins a group.
        guard ToolGrouper.isGroupable(item), !context.runs.hasNestedChildren(at: rawIndex) else { return nil }
        let runDepth = item.depth
        var firstID = item.id
        var runMemberIDs: Set<String> = [item.id]
        var scan = rawIndex - 1
        while scan >= 0 {
            let candidate = rawItems[scan]
            if context.runs.looksPast(candidate) {
                scan -= 1
                continue
            }
            guard candidate.depth == runDepth, ToolGrouper.isGroupable(candidate) else { break }
            firstID = candidate.id
            runMemberIDs.insert(candidate.id)
            scan -= 1
        }
        let innerGroupID = "tool-group-\(firstID)"
        if expandedGroupIDs.contains(innerGroupID) {
            let hiddenInCollapsedWorkGroup = runDepth == 0
                && context.indexByID[innerGroupID] == nil
                && context.indexByID[firstID] == nil
                && (context.groupIDByRawItemID[firstID]?.hasPrefix(ToolGrouper.workGroupIDPrefix) == true)
            if !hiddenInCollapsedWorkGroup {
                return innerGroupID
            }
        }
        guard runDepth == 0 else { return nil }
        if let owner = openWorkGroup(holding: firstID, in: context),
           firstID == item.id
            || isRunInlined(runMemberIDs, firstID: firstID, innerGroupID: innerGroupID, under: owner, in: context)
        {
            return owner
        }
        if firstID == item.id, scan >= 0, rawItems[scan].depth == runDepth {
            return openWorkGroup(holding: rawItems[scan].id, in: context)
        }
        return nil
    }

    private func openWorkGroup(holding rawID: String, in context: FoldContext) -> String? {
        if let owner = context.groupIDByRawItemID[rawID],
           owner.hasPrefix(ToolGrouper.workGroupIDPrefix),
           expandedGroupIDs.contains(owner)
        {
            return owner
        }
        let items = context.rows
        let displayID = context.groupIDByRawItemID[rawID] ?? context.narrationIDByRawItemID[rawID] ?? rawID
        guard let displayIdx = context.indexByID[displayID],
              items.indices.contains(displayIdx),
              items[displayIdx].depth > 0
        else { return nil }
        var walk = displayIdx - 1
        while walk >= 0 {
            if items[walk].depth == 0 {
                let id = items[walk].id
                return (id.hasPrefix(ToolGrouper.workGroupIDPrefix) && expandedGroupIDs.contains(id))
                    ? id
                    : nil
            }
            walk -= 1
        }
        return nil
    }

    private func isRunInlined(
        _ runMemberIDs: Set<String>, firstID: String, innerGroupID: String, under ownerID: String,
        in context: FoldContext
    ) -> Bool {
        let items = context.rows
        guard context.indexByID[innerGroupID] == nil,
              let ownerIdx = context.indexByID[ownerID],
              items.indices.contains(ownerIdx),
              case .toolGroup(let wg) = items[ownerIdx].payload,
              wg.isWorkGroup
        else { return false }
        if wg.isExpanded {
            // Already expanded: `firstID` is inlined iff it is mounted directly at depth 1.
            guard let firstIdx = context.indexByID[firstID], items.indices.contains(firstIdx) else {
                return false
            }
            return items[firstIdx].depth == 1
        }
        // Currently collapsed (about to expand in `toggleToolGroupExpansion`): an expanded
        // work group flattens every inner run, so `firstID`'s run lands at depth 1.
        guard ownerID.hasPrefix(ToolGrouper.digestIDPrefix) else { return true }
        // A digest only inlines its run when it has no inner `.toolGroup` steps and no tool
        // entries outside `runMemberIDs` (otherwise `firstID` + `item` would form a collapsed
        // inner `tool-group-\(firstID)` inside it).
        for step in wg.workSteps {
            switch step {
            case .toolGroup:
                return false
            case .entry(let entry):
                if !runMemberIDs.contains(entry.id) { return false }
            case .note, .marker:
                break
            }
        }
        return true
    }

    // MARK: Projecting

    func inputs(in context: FoldContext) -> ProjectionInputs {
        let settings = context.settings
        return ProjectionInputs(
            groupTools: settings.groupTools,
            hideThinking: !settings.showThinking,
            expandedGroupIDs: expandedGroupIDs,
            absorbPulses: absorbPulses,
            heldOpenIDs: tailHeldCommandIDs.isEmpty
                ? context.heldCardIDs : context.heldCardIDs.union(tailHeldCommandIDs),
            demoteNotes: settings.demoteNotes,
            expandedNoteIDs: expandedNoteIDs,
            expansion: .init(automatic: settings.autoExpand, collapsed: collapsedGroupIDs),
            listedSectionIDs: listedSectionIDs,
            openEventIDs: toggledEventIDs,
            foldFinishedWork: settings.foldsFinishedWork && !settings.isFinding,
            itemizedTurnIDs: Set(itemizedTurnRows.keys),
            turnElapsed: turnElapsed,
            foldSteps: settings.foldsStepsNow,
            closingThoughtID: closingThoughtID,
            foldSections: settings.foldsSectionsNow,
            heldSectionIDs: Set(heldSectionRows.keys))
    }

    /// Project the rows with `run`, as often as it takes to keep back every fold that would
    /// take rows from the reader, and to open what must not close under them.
    ///
    /// `pulsingRow` is a card visibly folding in: the group it lands in pulses. `run` must not
    /// use this value; it is given all it needs.
    func project(
        in context: FoldContext, turnFolds: TurnFolds, bypassCommandSectionHolds: Bool,
        inheritSplitWorkGroupOpenState: Bool, pulsingRow: String?,
        run runInputs: (ProjectionInputs) -> ToolGrouper.Projection
    ) -> ToolGrouper.Projection {
        func run(_ inputs: ProjectionInputs) -> ToolGrouper.Projection {
            guard case .endOfSection(let id) = turnFolds else { return runInputs(inputs) }
            var inputs = inputs
            inputs.closedSectionIDs = [id]
            return runInputs(inputs)
        }
        let canOpenGroups = context.settings.groupTools && !context.rows.isEmpty
        if canOpenGroups && inheritSplitWorkGroupOpenState {
            openGroupsSplitFromOpenOnes(in: context, run: run)
        }

        // First projection to discover target group ID for any absorb pulse.
        var projection = projectHoldingFolds(
            in: context, turnFolds: turnFolds, bypassCommandSectionHolds: bypassCommandSectionHolds, run: run)
        if canOpenGroups && openNewGroupsOverOpenRows(projection, in: context) {
            projection = projectHoldingCommandSections(
                in: context, bypassCommandSectionHolds: bypassCommandSectionHolds, run: run)
        }
        if let pulsingRow,
           let targetGroupID = projection.groupIDByRawItemID[pulsingRow],
           !expandedGroupIDs.contains(targetGroupID)
        {
            absorbPulses[targetGroupID, default: 0] &+= 1
            projection = run(inputs(in: context))
        }
        return projection
    }

    // MARK: Folding a `Commands` section
    //
    // A `Commands` section over `ToolGrouper.sectionListLimit` folds into one row, and
    // a command that settles later joins that row. Either takes rows that are on display
    // off the screen, so it waits while it would pull answer text on screen upward (the
    // hard rule in `ShrinkHolds`) or shut a command the reader has open or
    // selected:
    //
    // - a listed section about to fold stays a list (`listedSectionIDs`), the settling
    //   command filing into it as it always did;
    // - a command about to join an already folded section keeps its row below the rollup
    //   (`tailHeldCommandIDs`), as if still running.
    //
    // Every projection passes through `projectHoldingCommandSections`, whatever caused it, and
    // the holds are decided afresh each time from what the projection would do unhindered,
    // so no path folds rows the reader is looking at and nothing stays held by mistake. A
    // section that arrives over the limit (history, a catch-up) has nothing on display
    // and folds.

    /// The commands listed under the heading at `headingIndex`, by ID.
    private func listedCommandIDs(underHeadingAt headingIndex: Int, in items: [TranscriptItem]) -> [String] {
        var ids: [String] = []
        var scan = headingIndex + 1
        while scan < items.count {
            let row = items[scan]
            if row.depth > 0 {
                scan += 1
                continue
            }
            guard case .tool(let call, _) = row.payload, call.isBackgroundJob else { break }
            ids.append(row.id)
            scan += 1
        }
        return ids
    }

    /// Whether folding `commandIDs` away, the first row on display being `firstShownID`,
    /// would take something from the reader.
    private func commandFoldDisturbsReader(
        firstShownID: String, commandIDs: [String], in context: FoldContext
    ) -> Bool {
        commandIDs.contains(where: context.isInUse(rawID:)) || context.wouldMoveVisibleAnswer(firstShownID)
    }

    /// Project, keeping commands that are on display from folding into a `Commands`
    /// section row while that would disturb the reader.
    private func projectHoldingCommandSections(
        in context: FoldContext, bypassCommandSectionHolds: Bool,
        run: (ProjectionInputs) -> ToolGrouper.Projection
    ) -> ToolGrouper.Projection {
        listedSectionIDs.removeAll(keepingCapacity: true)
        tailHeldCommandIDs.removeAll(keepingCapacity: true)
        let projection = run(inputs(in: context))
        guard context.settings.groupTools, !bypassCommandSectionHolds else { return projection }

        for item in projection.items {
            guard case .toolGroup(let payload) = item.payload,
                  payload.isCommandSection, !payload.isExpanded
            else { continue }
            let shown = payload.entries.map(\.id).filter { context.indexByID[$0] != nil }
            guard !shown.isEmpty else { continue }
            if let index = context.indexByID[item.id] {
                // The reader is collapsing a section they opened: theirs to shut.
                if case .toolGroup(let displayed) = context.rows[index].payload, displayed.isExpanded { continue }
                // Already folded: these settled below it and are about to join it.
                for id in shown where commandFoldDisturbsReader(firstShownID: id, commandIDs: [id], in: context) {
                    tailHeldCommandIDs.insert(id)
                }
            } else {
                let headingID = ToolGrouper.commandHeadingID(forSectionID: item.id)
                let firstShownID = context.indexByID[headingID] != nil ? headingID : shown[0]
                if commandFoldDisturbsReader(firstShownID: firstShownID, commandIDs: shown, in: context) {
                    listedSectionIDs.insert(item.id)
                }
            }
        }
        return listedSectionIDs.isEmpty && tailHeldCommandIDs.isEmpty ? projection : run(inputs(in: context))
    }

    // MARK: Folding a finished turn's work
    //
    // A turn that ends live has its work on display, and folding it takes those rows away. It
    // waits in `itemizedTurnRows` until none of them is on screen or in use, so nothing the
    // reader is looking at ever disappears or moves. The exception is the line or so showing
    // above an answer the view stopped at, whose room is meant for the fold's row. Only a projection asked to
    // (`TurnFolds`: the turn just ended, or a later check) lets a turn go: with
    // nothing else changing, the scroll position makes up for the lost rows exactly. History
    // has nothing on display and folds as it loads.

    /// Whether folding `rowIDs` away would take something the reader can see or is using.
    /// Of rows above `givesWayAbove`, only what is below it counts as seen.
    private func turnFoldDisturbsReader(
        _ rowIDs: [String], givesWayAbove: CGFloat? = nil, in context: FoldContext
    ) -> Bool {
        let viewport = context.viewport ?? .zero
        let top = max(viewport.minY, givesWayAbove ?? viewport.minY)
        return rowIDs.contains { id in
            guard let index = context.indexByID[id], context.entries.indices.contains(index) else { return false }
            if isRowInUse(at: index, in: context) { return true }
            let entry = context.entries[index]
            return entry.yOffset < viewport.maxY && entry.yOffset + entry.height > top + 0.5
        }
    }

    /// The rows on display in the turn `turnID` opened that are not among `newIDs`. Read from
    /// what is shown, since the fold may name a row's group rather than the row (a `Commands`
    /// section still listed, say).
    private func displayedRows(
        ofTurn turnID: String, missingFrom newIDs: Set<String>, in context: FoldContext
    ) -> [String] {
        guard let start = context.indexByID[turnID] else { return [] }
        return context.rows[(start + 1)...]
            .prefix { !ToolGrouper.Projection.startsSegment($0) }
            .map(\.id).filter { !newIDs.contains($0) && $0 != EditFold.rowID }
    }

    /// Project, keeping back every fold that would take rows from the reader.
    private func projectHoldingFolds(
        in context: FoldContext, turnFolds: TurnFolds, bypassCommandSectionHolds: Bool,
        run: (ProjectionInputs) -> ToolGrouper.Projection
    ) -> ToolGrouper.Projection {
        switch turnFolds {
        case .none: break
        case .clearOfReader:
            heldSectionRows = heldSectionRows.filter { turnFoldDisturbsReader($0.value, in: context) }
        case .endOfSection, .all: heldSectionRows.removeAll()
        }
        let projection = projectHoldingTurnFolds(
            in: context, turnFolds: turnFolds, bypassCommandSectionHolds: bypassCommandSectionHolds, run: run)
        guard turnFolds != .all else { return projection }
        var held: [String: [String]] = [:]
        if context.settings.foldsSectionsNow {
            held = sectionFoldsToHold(projection, turnFolds: turnFolds, in: context)
        }
        if context.settings.foldsStepsNow {
            held.merge(stepFoldsToHold(projection, turnFolds: turnFolds, in: context)) { section, _ in section }
        }
        guard !held.isEmpty else { return projection }
        heldSectionRows.merge(held) { _, new in new }
        return projectHoldingTurnFolds(
            in: context, turnFolds: turnFolds, bypassCommandSectionHolds: bypassCommandSectionHolds, run: run)
    }

    /// The steps of the turn on display that `projection` newly folds and that have to wait, by
    /// their thought's ID, with the rows on display each would take.
    private func stepFoldsToHold(
        _ projection: ToolGrouper.Projection, turnFolds: TurnFolds, in context: FoldContext
    ) -> [String: [String]] {
        let rows = context.rows
        var held: [String: [String]] = [:]
        var newIDs: Set<String>?
        var end = rows.count
        for index in rows.indices.reversed() {
            let row = rows[index]
            if ToolGrouper.Projection.startsSegment(row) { break }
            guard EarlierSteps.belongsToRun(row) || LiveHeading.isOwnRow(row), !EarlierSteps.isRow(row) else {
                end = index
                continue
            }
            guard EarlierSteps.startsStep(row) else { continue }
            defer { end = index }
            guard let owner = projection.groupIDByRawItemID[row.id], owner.hasPrefix(EarlierSteps.idPrefix)
            else { continue }
            // The reader closing the row takes its steps with it.
            if let group = context.indexByID[owner], case .toolGroup(let payload) = rows[group].payload,
               payload.isExpanded { continue }
            let surviving = newIDs ?? Set(projection.items.map(\.id))
            newIDs = surviving
            // The heading follows the new step; its ID stays on screen indefinitely.
            let leaving = (index..<end).filter { !LiveHeading.isOwnRow(rows[$0]) && !surviving.contains(rows[$0].id) }
            let rowIDs = leaving.map { rows[$0].id }
            let waits = turnFolds == .clearOfReader || context.isScrolledBack
                ? turnFoldDisturbsReader(rowIDs, in: context)
                : leaving.contains { isRowInUse(at: $0, in: context) } || rowIDs.contains(where: context.wouldMoveVisibleAnswer)
            if waits { held[row.id] = rowIDs }
        }
        return held
    }

    /// The sections `projection` newly folds that have to wait, with the rows on display each
    /// would take.
    private func sectionFoldsToHold(
        _ projection: ToolGrouper.Projection, turnFolds: TurnFolds, in context: FoldContext
    ) -> [String: [String]] {
        let items = context.rows
        var folding: [(id: String, rows: Range<Int>)] = []
        var newIDs: Set<String>?
        for item in projection.items {
            guard case .toolGroup(let payload) = item.payload, payload.turnWork?.isRunning == true,
                  !payload.isExpanded, Self.isStretch(item.id), context.indexByID[item.id] == nil
            else { continue }
            let surviving = newIDs ?? Set(projection.items.map(\.id))
            newIDs = surviving
            // Read from what is shown: the fold can name a row's group rather than the row.
            let taken = items.indices.filter {
                projection.groupIDByRawItemID[items[$0].id] == item.id && !surviving.contains(items[$0].id)
            }
            guard let first = taken.first, let last = taken.last else { continue }
            folding.append((item.id, first..<last + 1))
        }

        var held: [String: [String]] = [:]
        // Last first: a section folds in place only if the text below it goes too.
        var leaving = IndexSet()
        for (id, rows) in folding.reversed() {
            let rowIDs = items[rows].map(\.id)
            let waits = switch turnFolds {
            case .clearOfReader: turnFoldDisturbsReader(rowIDs, in: context)
            case .endOfSection: !canFoldInPlace(rows, below: leaving, in: context)
            case .none, .all: true
            }
            if waits { held[id] = rowIDs } else { leaving.insert(integersIn: rows) }
        }
        return held
    }

    /// Whether `rows`, at the end of the transcript but for `leaving`, can shrink to a
    /// headline where they stand: the reader follows the turn and isn't using them, all of
    /// them are in view, and nothing that stays is below. A tall section waits, since
    /// folding it would leave much of the window blank until the turn fills it again.
    private func canFoldInPlace(_ rows: Range<Int>, below leaving: IndexSet, in context: FoldContext) -> Bool {
        guard let viewport = context.viewport, context.entries.indices.contains(rows.upperBound - 1),
              !rows.contains(where: { isRowInUse(at: $0, in: context) })
        else { return false }
        let top = context.entries[rows.lowerBound].yOffset
        if top >= viewport.maxY { return true }
        let last = context.entries[rows.upperBound - 1]
        guard context.followsBottom, top >= viewport.minY - 0.5,
              last.yOffset + last.height - top <= viewport.height / 2
        else { return false }
        return (rows.upperBound..<context.rows.count).allSatisfy(leaving.contains)
    }

    private func projectHoldingTurnFolds(
        in context: FoldContext, turnFolds: TurnFolds, bypassCommandSectionHolds: Bool,
        run: (ProjectionInputs) -> ToolGrouper.Projection
    ) -> ToolGrouper.Projection {
        let answerTop = turnFolds == .clearOfReader ? context.heldAnswerTop() : nil
        switch turnFolds {
        case .none, .endOfSection: break
        case .clearOfReader:
            itemizedTurnRows = itemizedTurnRows.filter {
                turnFoldDisturbsReader($0.value, givesWayAbove: answerTop, in: context)
            }
        case .all: itemizedTurnRows.removeAll()
        }
        let projection = projectHoldingCommandSections(
            in: context, bypassCommandSectionHolds: bypassCommandSectionHolds, run: run)
        guard context.settings.foldsFinishedWork, turnFolds != .all else { return projection }
        let newIDs = Set(projection.items.map(\.id))
        let folding = Set(projection.items.compactMap { item -> String? in
            guard case .toolGroup(let payload) = item.payload, let work = payload.turnWork, !work.isRunning,
                  // A group that only got the label takes no row.
                  Self.isStretch(item.id), context.indexByID[work.turnID] != nil
            else { return nil }
            // One the reader opened shows its rows, but no longer a summary of their steps.
            let takesRows = payload.isExpanded
                ? displayedRows(ofTurn: work.turnID, missingFrom: newIDs, in: context).contains {
                    $0.hasPrefix(EarlierSteps.idPrefix)
                }
                : context.indexByID[item.id] == nil
            return takesRows ? work.turnID : nil
        })
        guard !folding.isEmpty else { return projection }
        var holds = false
        for turnID in folding {
            let rows = displayedRows(ofTurn: turnID, missingFrom: newIDs, in: context)
            // A summary of steps and the row that replaces it have the same height and trailing gap.
            if rows.allSatisfy({ isReplacedInPlace($0, by: projection, in: context) }) { continue }
            guard turnFolds == .clearOfReader
                ? turnFoldDisturbsReader(rows, givesWayAbove: answerTop, in: context) : !rows.isEmpty
            else { continue }
            itemizedTurnRows[turnID] = rows
            holds = true
        }
        return holds
            ? projectHoldingCommandSections(
                in: context, bypassCommandSectionHolds: bypassCommandSectionHolds, run: run)
            : projection
    }

    /// Whether `id` names a row that stands for rows between two messages.
    private static func isStretch(_ id: String) -> Bool {
        id.hasPrefix(TurnWork.idPrefix) || id.hasPrefix(WorkSection.idPrefix)
    }

    /// Whether `rowID` is the summary of a stretch's steps, and all that its fold takes.
    private func isReplacedInPlace(
        _ rowID: String, by projection: ToolGrouper.Projection, in context: FoldContext
    ) -> Bool {
        guard let index = context.indexByID[rowID], EarlierSteps.isRow(context.rows[index]),
              context.rows[index].spacingAfter == TurnWork.spacingAfter, !isRowInUse(at: index, in: context),
              case .toolGroup(let previous) = context.rows[index].payload, let entry = previous.entries.first,
              let owner = projection.groupIDByRawItemID[entry.id]
        else { return false }
        return Self.isStretch(owner)
    }

    /// The stretch of work that ends where the message `messageID` is about to begin, and its
    /// first row.
    func sectionEnding(
        beforeMessage messageID: String, in context: FoldContext
    ) -> (id: String, firstRowID: String)? {
        let items = context.rows
        guard let opener = items.lastIndex(where: ToolGrouper.Projection.startsSegment),
              let last = ToolGrouper.Projection.stretches(
                  in: items, opener + 1..<items.count, turnID: items[opener].id).last,
              // A report can be drawn in the middle of a message, which goes on after it.
              let message = last.messageRowID.flatMap({ context.indexByID[$0] }),
              Narration.messageID(for: items[message]) != messageID, !last.leadsToMessage
        else { return nil }
        return (last.id, items[last.rows.lowerBound].id)
    }

    // MARK: Checking held folds again
    //
    // Scrolling can take held rows out of the reader's way with nothing re-projecting, so the
    // view looks again after a layout pass, at most one check at a time.

    /// Whether to schedule a check: something held might fold, and no check is due already.
    /// The context is only built once something that needs it is held, as this is asked on
    /// every layout pass.
    func wantsCheck(in context: @autoclosure () -> FoldContext) -> Bool {
        guard !isCheckScheduled else { return false }
        if !listedSectionIDs.isEmpty || !tailHeldCommandIDs.isEmpty { return true }
        return !(itemizedTurnRows.isEmpty && heldSectionRows.isEmpty) && canFoldHeldWork(in: context())
    }

    func checkScheduled() { isCheckScheduled = true }

    func checkStarted() { isCheckScheduled = false }

    /// Whether a held turn or section is out of the reader's way.
    func canFoldHeldWork(in context: FoldContext) -> Bool {
        if !itemizedTurnRows.isEmpty {
            let answerTop = context.heldAnswerTop()
            if itemizedTurnRows.values.contains(where: {
                !turnFoldDisturbsReader($0, givesWayAbove: answerTop, in: context)
            }) { return true }
        }
        return canFoldHeldSection(in: context)
    }

    func canFoldHeldSection(in context: FoldContext) -> Bool {
        heldSectionRows.values.contains { !turnFoldDisturbsReader($0, in: context) }
    }

    /// Whether any held command can fold by now, and whether one that can reaches below the
    /// top of the viewport, where its fold shows.
    func heldCommandFolds(in context: FoldContext) -> (anyCanFold: Bool, anyOnScreen: Bool) {
        let viewportTop = context.viewport?.origin.y ?? 0
        func isOnScreen(_ id: String) -> Bool {
            guard let index = context.indexByID[id], context.entries.indices.contains(index) else { return false }
            return context.entries[index].yOffset + context.entries[index].height > viewportTop + 0.5
        }
        var anyCanFold = false
        var anyOnScreen = false
        for sectionID in listedSectionIDs {
            let headingID = ToolGrouper.commandHeadingID(forSectionID: sectionID)
            guard let headingIndex = context.indexByID[headingID] else {
                anyCanFold = true
                continue
            }
            let commandIDs = listedCommandIDs(underHeadingAt: headingIndex, in: context.rows)
            if !commandFoldDisturbsReader(firstShownID: headingID, commandIDs: commandIDs, in: context) {
                anyCanFold = true
                if isOnScreen(commandIDs.last ?? headingID) { anyOnScreen = true }
            }
        }
        for id in tailHeldCommandIDs
            where !commandFoldDisturbsReader(firstShownID: id, commandIDs: [id], in: context)
        {
            anyCanFold = true
            if isOnScreen(id) { anyOnScreen = true }
        }
        return (anyCanFold, anyOnScreen)
    }

    /// True while a `Commands` section over the limit is kept as a list.
    func isHoldingCommandSection(_ id: String) -> Bool { listedSectionIDs.contains(id) }

    /// True while a finished turn is kept itemized.
    func isHoldingTurn(_ turnID: String) -> Bool { itemizedTurnRows[turnID] != nil }

    /// True while a section the turn has moved on from is kept itemized.
    func isHoldingSection(firstRowID: String) -> Bool {
        heldSectionRows[WorkSection.id(forFirstRowID: firstRowID)] != nil
    }

    // MARK: Groups that open on their own

    /// When toggling Thinking on (`false -> true`), a single expanded work group, digest,
    /// edit/command section, or tool group can split across `.thinking` separators into
    /// newly-ID'd trailing groups. Inherit open state onto each newly split group's own ID
    /// (unless the reader previously collapsed it) so visible rows don't vanish, while
    /// keeping every split group independent for later expand/collapse actions.
    private func openGroupsSplitFromOpenOnes(
        in context: FoldContext, run: (ProjectionInputs) -> ToolGrouper.Projection
    ) {
        let openRows = TranscriptOpenRows(in: context.rows)
        guard !openRows.isEmpty else { return }
        // Twice: opening a work group brings up the groups inside it.
        for _ in 0..<2 {
            let probe = run(inputs(in: context))
            var inherited = false
            for projectedItem in probe.items {
                guard let payload = newClosedGroup(projectedItem, in: context), openRows.isAnyInside(payload)
                else { continue }
                expandedGroupIDs.insert(projectedItem.id)
                inherited = true
            }
            if !inherited { break }
        }
    }

    /// The payload of a collapsed group that is not on display yet and that the reader never
    /// closed: the only kind that may open on its own.
    private func newClosedGroup(
        _ item: TranscriptItem, in context: FoldContext
    ) -> ToolGroupPayload? {
        guard case .toolGroup(let payload) = item.payload,
              !payload.isExpanded, !collapsedGroupIDs.contains(item.id),
              context.indexByID[item.id] == nil
        else { return nil }
        return payload
    }

    /// If a brand-new collapsed work group forms while the reader already has one of its
    /// notes, inner tool groups, or visible level-1 tools expanded, auto-open the work group
    /// instead of shutting what they were reading. Once the work group already existed,
    /// explicit collapses keep it collapsed. Returns whether any opened.
    private func openNewGroupsOverOpenRows(
        _ projection: ToolGrouper.Projection, in context: FoldContext
    ) -> Bool {
        let items = context.rows
        var opened = false
        for projectedItem in projection.items {
            guard let payload = newClosedGroup(projectedItem, in: context) else { continue }
            if payload.isAgentReceipt {
                // A second sub-agent joined one the reader has open.
                let isOver = payload.entries.contains { entry in
                    guard let index = context.indexByID[entry.id], items.indices.contains(index),
                          case .tool(_, true) = items[index].payload else { return false }
                    return true
                }
                if isOver {
                    expandedGroupIDs.insert(projectedItem.id)
                    opened = true
                }
            } else if payload.isWorkGroup {
                if hasOpenChild(payload, in: context) {
                    expandedGroupIDs.insert(projectedItem.id)
                    opened = true
                }
            } else if !payload.isNestedGroup, projectedItem.depth > 0 {
                // An expanded single-run work group grew a second tool run, materializing
                // an inner tool group over rows that were already mounted directly at depth 1.
                let hadVisibleInlinedChild = payload.entries.contains { entry in
                    guard let oldIdx = context.indexByID[entry.id], items.indices.contains(oldIdx) else {
                        return false
                    }
                    return items[oldIdx].depth == 1
                }
                if hadVisibleInlinedChild {
                    expandedGroupIDs.insert(projectedItem.id)
                    opened = true
                }
            }
        }
        return opened
    }

    private func hasOpenChild(_ workGroup: ToolGroupPayload, in context: FoldContext) -> Bool {
        func isRawItemExpanded(_ rawID: String) -> Bool {
            guard let rawIdx = context.rawIndexByID[rawID], context.runs.rows.indices.contains(rawIdx) else {
                return false
            }
            switch context.runs.rows[rawIdx].payload {
            case .tool(_, true), .diff(_, true): return true
            default: return false
            }
        }
        /// Open because the reader opened it, not a live edit that opened itself.
        func isOpenedByReader(_ rawID: String) -> Bool {
            guard isRawItemExpanded(rawID) else { return false }
            if let index = context.indexByID[rawID], context.rows.indices.contains(index),
               case .diff = context.rows[index].payload {
                return readerToggledDiffIDs.contains(rawID)
            }
            return true
        }
        return workGroup.workSteps.contains { step in
            switch step {
            case .note(let id, _, _): return expandedNoteIDs.contains(id)
            case .toolGroup(let id, _, _, _, _): return expandedGroupIDs.contains(id)
            case .entry(let entry):
                let isOpen = workGroup.turnWork == nil && workGroup.section == nil
                    ? isRawItemExpanded(entry.id) : isOpenedByReader(entry.id)
                return (isOpen && context.indexByID[entry.id] != nil)
                    || expandedGroupIDs.contains("tool-group-\(entry.id)")
            // Its row is in the `Commands` or `Sub-agents` section, not the rollup.
            case .marker: return false
            }
        }
    }
}
