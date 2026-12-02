import AppKit
import SwiftUI

/// How session rows are ordered inside each sidebar project folder.
enum PCodeSidebarSortMode: String, CaseIterable, Equatable {
    /// Conveyor-belt grouping: Needs you -> Running -> Inactive (starred, then newest).
    case byStatus = "status"
    /// Classic order: drafts, starred, open, hosted, recent.
    case classic = "classic"

    var title: String {
        switch self {
        case .byStatus: return "Group by Status"
        case .classic: return "Open, Then Recent"
        }
    }

    var shortHelp: String {
        switch self {
        case .byStatus: return "Sessions grouped by status (Needs you, Running, Idle)"
        case .classic: return "Sessions grouped by open, hosted, and recent"
        }
    }
}

/// Logical sections inside a project folder when `PCodeSidebarSortMode.byStatus` is active.
enum PCodeSidebarSectionKind: String, Equatable, Hashable, CaseIterable {
    case drafts
    case needsYou
    case running
    case inactive

    /// Dim label rendered above the section when status headers are shown (nil for drafts).
    var title: String? {
        switch self {
        case .drafts: return nil
        case .needsYou: return "Needs you"
        case .running: return "Running"
        case .inactive: return "Idle"
        }
    }

    /// Whether the section header shows a live item count alongside its title.
    var showsCount: Bool {
        switch self {
        case .needsYou, .running: return true
        case .drafts, .inactive: return false
        }
    }
}

/// Pins the selected row in `Needs you` while the user is reading or resolving it so it
/// does not jump out from under the cursor when dwell marks it read or an error is cleared.
struct PCodeSidebarStickyRow: Equatable {
    let key: String
    /// Preserves the row's sub-priority inside `Needs you` if it was waiting when selected.
    let wasWaiting: Bool
    /// Preserves the row's queue arrival timestamp while sticky.
    let arrivedAt: Date?
}

/// Pure conveyor-belt bucketing and sorting rules for one folder's sidebar rows.
enum PCodeSidebarGrouping {
    struct Candidate<ID: Hashable> {
        let id: ID
        let key: String
        let isDraft: Bool
        let isStarred: Bool
        let activity: PCodeSessionPane.Activity
        let isUnread: Bool
        /// When the row began waiting for user input/approval.
        let waitingSince: Date?
        /// When the row's latest turn finished or failed (queue order in `Needs you`).
        let finishedAt: Date?
        /// When the row started running (start order in `Running`).
        let runningSince: Date?
        /// Most recent response or creation date (newest-first order in `Inactive`).
        let recencyDate: Date?
    }

    struct Section<ID: Hashable>: Equatable {
        let kind: PCodeSidebarSectionKind
        let ids: [ID]
    }

    /// Return a sticky pin when selecting a row that is currently in `Needs you`; nil otherwise.
    static func sticky(
        forSelectedKey key: String?,
        isDraft: Bool,
        activity: PCodeSessionPane.Activity,
        isUnread: Bool,
        waitingSince: Date?,
        finishedAt: Date?
    ) -> PCodeSidebarStickyRow? {
        guard let key, !key.isEmpty, !isDraft else { return nil }
        if activity == .waiting {
            return PCodeSidebarStickyRow(key: key, wasWaiting: true, arrivedAt: waitingSince ?? finishedAt)
        }
        if activity == .running {
            return nil
        }
        if activity == .failed || isUnread {
            return PCodeSidebarStickyRow(key: key, wasWaiting: false, arrivedAt: finishedAt)
        }
        return nil
    }

    /// Partition and sort a folder's rows into non-empty conveyor-belt sections:
    /// 1. `drafts`: blank new panes (preserves input order)
    /// 2. `needsYou`: waiting first, then failed/unread/sticky, oldest arrival first (FIFO queue)
    /// 3. `running`: actively running turns, oldest start first
    /// 4. `inactive`: starred first, then everything else newest first
    static func sections<ID: Hashable>(
        _ candidates: [Candidate<ID>],
        sticky: PCodeSidebarStickyRow? = nil
    ) -> [Section<ID>] {
        var drafts: [(id: ID, offset: Int)] = []
        var needsYou: [(id: ID, isWaiting: Bool, date: Date?, offset: Int)] = []
        var running: [(id: ID, date: Date?, offset: Int)] = []
        var inactive: [(id: ID, isStarred: Bool, date: Date?, offset: Int)] = []

        for (offset, candidate) in candidates.enumerated() {
            if candidate.isDraft {
                drafts.append((candidate.id, offset))
                continue
            }
            if candidate.activity == .waiting {
                needsYou.append((candidate.id, true, candidate.waitingSince ?? candidate.finishedAt, offset))
                continue
            }
            if candidate.activity == .running {
                running.append((candidate.id, candidate.runningSince ?? candidate.recencyDate, offset))
                continue
            }
            if let sticky, candidate.key == sticky.key {
                needsYou.append((candidate.id, sticky.wasWaiting, sticky.arrivedAt ?? candidate.finishedAt, offset))
                continue
            }
            if candidate.activity == .failed || candidate.isUnread {
                needsYou.append((candidate.id, false, candidate.finishedAt, offset))
                continue
            }
            inactive.append((candidate.id, candidate.isStarred, candidate.recencyDate, offset))
        }

        needsYou.sort { lhs, rhs in
            if lhs.isWaiting != rhs.isWaiting { return lhs.isWaiting }
            switch (lhs.date, rhs.date) {
            case (let a?, let b?) where a != b: return a < b
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }

        running.sort { lhs, rhs in
            switch (lhs.date, rhs.date) {
            case (let a?, let b?) where a != b: return a < b
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }

        inactive.sort { lhs, rhs in
            if lhs.isStarred != rhs.isStarred { return lhs.isStarred }
            switch (lhs.date, rhs.date) {
            case (let a?, let b?) where a != b: return a > b
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }

        var result: [Section<ID>] = []
        if !drafts.isEmpty { result.append(Section(kind: .drafts, ids: drafts.map(\.id))) }
        if !needsYou.isEmpty { result.append(Section(kind: .needsYou, ids: needsYou.map(\.id))) }
        if !running.isEmpty { result.append(Section(kind: .running, ids: running.map(\.id))) }
        if !inactive.isEmpty { result.append(Section(kind: .inactive, ids: inactive.map(\.id))) }
        return result
    }

    /// Quiet folders (no `Needs you` and no `Running` rows) show no section headers so
    /// they look identical to classic mode.
    static func shouldShowSectionHeaders<ID>(for sections: [Section<ID>]) -> Bool {
        sections.contains { $0.kind == .needsYou || $0.kind == .running }
    }

    /// Fork-tree priority tier for a row within its status section.
    /// In `Needs you`, waiting (or sticky-waiting) rows take tier 0 above unread/failed (tier 1)
    /// so an urgent waiting fork is never nested or hidden under an unread/failed parent.
    /// In `Idle`, starred rows take tier 0 above unstarred (tier 1).
    static func forkTier(
        in section: PCodeSidebarSectionKind,
        isStarred: Bool,
        activity: PCodeSessionPane.Activity,
        isStickyWaiting: Bool
    ) -> Int {
        switch section {
        case .needsYou:
            return (activity == .waiting || isStickyWaiting) ? 0 : 1
        case .inactive:
            return isStarred ? 0 : 1
        case .drafts, .running:
            return 0
        }
    }
}

/// Tracks when each sidebar row entered `.running` or `.waiting` so the conveyor-belt
/// sections keep stable start order even as detached host heartbeats bump `updated`.
struct PCodeSidebarActivityTracker: Equatable {
    private(set) var runningSince: [String: Date] = [:]
    private(set) var waitingSince: [String: Date] = [:]

    mutating func sync(
        activities: [(key: String, activity: PCodeSessionPane.Activity, fallbackDate: Date?)],
        now: Date = Date()
    ) {
        var activeRunning: Set<String> = []
        var activeWaiting: Set<String> = []
        for entry in activities where !entry.key.isEmpty {
            switch entry.activity {
            case .running:
                activeRunning.insert(entry.key)
                if runningSince[entry.key] == nil {
                    runningSince[entry.key] = entry.fallbackDate ?? now
                }
            case .waiting:
                activeWaiting.insert(entry.key)
                if waitingSince[entry.key] == nil {
                    waitingSince[entry.key] = entry.fallbackDate ?? now
                }
                // Preserve running start time across mid-turn approvals so approving keeps
                // the session's original slot in `Running`.
                if runningSince[entry.key] != nil {
                    activeRunning.insert(entry.key)
                }
            case .idle, .failed:
                break
            }
        }
        runningSince = runningSince.filter { activeRunning.contains($0.key) }
        waitingSince = waitingSince.filter { activeWaiting.contains($0.key) }
    }

    mutating func record(key: String, activity: PCodeSessionPane.Activity, at date: Date = Date()) {
        guard !key.isEmpty else { return }
        switch activity {
        case .running:
            waitingSince.removeValue(forKey: key)
            if runningSince[key] == nil { runningSince[key] = date }
        case .waiting:
            if waitingSince[key] == nil { waitingSince[key] = date }
        case .idle, .failed:
            runningSince.removeValue(forKey: key)
            waitingSince.removeValue(forKey: key)
        }
    }

    mutating func remap(from oldKey: String, to newKey: String) {
        guard !oldKey.isEmpty, !newKey.isEmpty, oldKey != newKey else { return }
        if let date = runningSince.removeValue(forKey: oldKey), runningSince[newKey] == nil {
            runningSince[newKey] = date
        }
        if let date = waitingSince.removeValue(forKey: oldKey), waitingSince[newKey] == nil {
            waitingSince[newKey] = date
        }
    }
}

/// One visual item inside a folder's `ForEach`.
enum PCodeSidebarFolderItem: Identifiable {
    case header(section: PCodeSidebarSectionKind, count: Int, isFirst: Bool)
    case row(PCodeSidebarForkTree.Entry, section: PCodeSidebarSectionKind? = nil)

    var id: String {
        switch self {
        case .header(let section, _, _): return "section-\(section.rawValue)"
        case .row(let entry, _): return entry.id
        }
    }

    /// Logical order key stable across `.recent`/`.dormant`/`.hosted` -> `.pane` waking so
    /// clicking an inactive session in place snaps selection immediately without re-animating.
    var orderKey: String {
        switch self {
        case .header(let section, _, _): return "section-\(section.rawValue)"
        case .row(let entry, _): return entry.row.key
        }
    }

    var rowEntry: PCodeSidebarForkTree.Entry? {
        if case .row(let entry, _) = self { return entry }
        return nil
    }

    var rowSection: PCodeSidebarSectionKind? {
        if case .row(_, let section) = self { return section }
        return nil
    }
}

/// Direction a relocating sidebar row is arriving from, used to give its entrance a subtle
/// directional settle without dragging its text through intermediate rows.
enum PCodeSidebarArrivalDirection: Equatable {
    case neutral
    case fromAbove
    case fromBelow
}

/// Minimal row identity and section snapshot fed into `PCodeSidebarTransitionPlanner`.
struct PCodeSidebarRowIdentitySnapshot: Equatable {
    let rowID: String
    let section: PCodeSidebarSectionKind?
}

/// Pure, deterministic, zero-delay planner for sidebar row transition identities.
///
/// Rows that stay in order (including a `Needs you` row settling into `Idle` at the exact
/// same relative row position when headers disappear) keep their SwiftUI identity and glide
/// smoothly. Rows that relocate across other rows (such as `Needs you` -> `Idle` past
/// `Running` or newer `Idle` sessions, or starring a row up across several rows) receive a
/// bumped render ID so the old slot tucks away cleanly and the new slot settles in without
/// colliding text over intermediate rows.
struct PCodeSidebarTransitionPlanner {
    struct ResolvedRow: Equatable {
        let renderID: String
        let arrivalDirection: PCodeSidebarArrivalDirection
    }

    private(set) var lastRows: [PCodeSidebarRowIdentitySnapshot]?
    private(set) var generations: [String: Int] = [:]
    private(set) var arrivalDirections: [String: PCodeSidebarArrivalDirection] = [:]

    /// Resolve stable or bumped render IDs for `rows`. Idempotent when `rows` matches the
    /// previous snapshot so repeated SwiftUI `body` evaluations never double-bump IDs.
    mutating func resolve(_ rows: [PCodeSidebarRowIdentitySnapshot]) -> [String: ResolvedRow] {
        if lastRows != rows {
            if let prev = lastRows {
                applyTransition(from: prev, to: rows)
            } else {
                for row in rows {
                    generations[row.rowID] = 0
                    arrivalDirections[row.rowID] = .neutral
                }
            }
            lastRows = rows
        }

        var result: [String: ResolvedRow] = [:]
        result.reserveCapacity(rows.count)
        for row in rows {
            let gen = generations[row.rowID, default: 0]
            result[row.rowID] = ResolvedRow(
                renderID: "\(row.rowID)#\(gen)",
                arrivalDirection: arrivalDirections[row.rowID] ?? .neutral
            )
        }
        return result
    }

    private mutating func applyTransition(
        from prev: [PCodeSidebarRowIdentitySnapshot],
        to next: [PCodeSidebarRowIdentitySnapshot]
    ) {
        let nextIDs = Set(next.map(\.rowID))
        let prevIDs = Set(prev.map(\.rowID))

        generations = generations.filter { nextIDs.contains($0.key) }
        arrivalDirections = arrivalDirections.filter { nextIDs.contains($0.key) }

        let prevSurviving = prev.filter { nextIDs.contains($0.rowID) }
        let nextSurviving = next.filter { prevIDs.contains($0.rowID) }

        var prevIndexByID: [String: Int] = [:]
        var prevSectionByID: [String: PCodeSidebarSectionKind?] = [:]
        prevIndexByID.reserveCapacity(prevSurviving.count)
        prevSectionByID.reserveCapacity(prevSurviving.count)
        for (idx, row) in prevSurviving.enumerated() {
            prevIndexByID[row.rowID] = idx
            prevSectionByID[row.rowID] = row.section
        }

        // Compute the longest increasing subsequence among rows that stayed in their section,
        // so stationary/shifting rows pushed by moving rows keep their identity while a row
        // jumping >= 2 slots within its section (e.g. starring from the bottom) relocates cleanly.
        let sameSectionSurviving: [(id: String, prevIdx: Int)] = nextSurviving.compactMap { row in
            guard let prevIdx = prevIndexByID[row.rowID],
                  prevSectionByID[row.rowID] == row.section
            else { return nil }
            return (row.rowID, prevIdx)
        }
        let backboneIDs = Self.longestIncreasingIDs(sameSectionSurviving)

        for (nextIdx, row) in nextSurviving.enumerated() {
            guard let prevIdx = prevIndexByID[row.rowID] else { continue }
            let sectionChanged = prevSectionByID[row.rowID] != row.section
            let movedAcrossRows = prevIdx != nextIdx
            let relocated: Bool
            if sectionChanged {
                relocated = movedAcrossRows
            } else {
                relocated = !backboneIDs.contains(row.rowID) && abs(nextIdx - prevIdx) >= 2
            }
            if relocated {
                generations[row.rowID, default: 0] += 1
                arrivalDirections[row.rowID] = nextIdx > prevIdx ? .fromAbove : .fromBelow
            } else {
                arrivalDirections[row.rowID] = .neutral
            }
        }

        for row in next where !prevIDs.contains(row.rowID) {
            generations[row.rowID] = generations[row.rowID] ?? 0
            arrivalDirections[row.rowID] = .neutral
        }
    }

    private static func longestIncreasingIDs(_ items: [(id: String, prevIdx: Int)]) -> Set<String> {
        let count = items.count
        guard count > 0 else { return [] }
        var length = Array(repeating: 1, count: count)
        var predecessor = Array(repeating: -1, count: count)
        var bestEnd = 0
        for i in 0..<count {
            for j in 0..<i where items[j].prevIdx < items[i].prevIdx {
                if length[j] + 1 > length[i] {
                    length[i] = length[j] + 1
                    predecessor[i] = j
                }
            }
            if length[i] > length[bestEnd] {
                bestEnd = i
            }
        }
        var result: Set<String> = []
        var cursor = bestEnd
        while cursor >= 0 {
            result.insert(items[cursor].id)
            cursor = predecessor[cursor]
        }
        return result
    }
}

/// Reference wrapper held via `@StateObject` in `PCodeFolderSectionView` so row transition IDs
/// resolve synchronously during `body` without triggering an extra 1-frame-late layout pass.
final class PCodeSidebarFolderTransitionState: ObservableObject {
    struct RenderItem: Identifiable {
        let id: String
        let item: PCodeSidebarFolderItem
        let arrivalDirection: PCodeSidebarArrivalDirection
    }

    private var planner = PCodeSidebarTransitionPlanner()

    func resolve(_ items: [PCodeSidebarFolderItem]) -> [RenderItem] {
        var seenRowKeys: Set<String> = []
        let rowKeyForEntry: (PCodeSidebarForkTree.Entry) -> String = { entry in
            seenRowKeys.insert(entry.row.key).inserted ? entry.row.key : entry.id
        }
        var keyByEntryID: [String: String] = [:]
        var snapshots: [PCodeSidebarRowIdentitySnapshot] = []
        for item in items {
            guard case .row(let entry, let section) = item else { continue }
            let stableKey = rowKeyForEntry(entry)
            keyByEntryID[entry.id] = stableKey
            snapshots.append(PCodeSidebarRowIdentitySnapshot(rowID: stableKey, section: section))
        }
        let resolved = planner.resolve(snapshots)
        return items.map { item in
            switch item {
            case .header:
                return RenderItem(id: item.id, item: item, arrivalDirection: .neutral)
            case .row(let entry, _):
                let stableKey = keyByEntryID[entry.id] ?? entry.row.key
                let plan = resolved[stableKey]
                return RenderItem(
                    id: plan?.renderID ?? stableKey,
                    item: item,
                    arrivalDirection: plan?.arrivalDirection ?? .neutral
                )
            }
        }
    }
}

/// Coordinated timing and transitions for sidebar status-group reorders.
enum PCodeSidebarMotion {
    /// Crisp, critically-damped spring: immediate launch with smooth landing and zero bounce.
    static let reorder: Animation = .snappy(duration: 0.17, extraBounce: 0)

    /// Section headers clear out faster than surviving rows glide into their slot so ghost
    /// labels never overlap rising titles, and appear once the opened gap is clear.
    static func headerTransition(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        return .asymmetric(
            insertion: .opacity
                .combined(with: .offset(y: -3))
                .animation(.easeOut(duration: 0.11).delay(0.035)),
            removal: .opacity
                .animation(.easeOut(duration: 0.055))
        )
    }

    /// Relocating rows tuck cleanly out of their old section before surviving rows reach the
    /// vacated space, then settle gently into their destination slot in sync with the spring.
    static func rowTransition(
        section: PCodeSidebarSectionKind?,
        arrivalDirection: PCodeSidebarArrivalDirection,
        reduceMotion: Bool
    ) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        let exitOffset: CGFloat
        switch section {
        case .needsYou: exitOffset = 5
        case .inactive: exitOffset = -5
        case .running, .drafts, nil: exitOffset = 0
        }
        let removal: AnyTransition = (exitOffset == 0
            ? AnyTransition.opacity.combined(with: .scale(scale: 0.985))
            : AnyTransition.opacity.combined(with: .offset(y: exitOffset)).combined(with: .scale(scale: 0.985)))
            .animation(.easeOut(duration: 0.065))

        let insertion: AnyTransition
        switch arrivalDirection {
        case .fromAbove:
            insertion = .opacity
                .combined(with: .offset(y: -5))
                .combined(with: .scale(scale: 0.985))
                .animation(.easeOut(duration: 0.125).delay(0.03))
        case .fromBelow:
            insertion = .opacity
                .combined(with: .offset(y: 5))
                .combined(with: .scale(scale: 0.985))
                .animation(.easeOut(duration: 0.125).delay(0.03))
        case .neutral:
            // Inherit the enclosing transaction's animation so non-animated updates stay instant.
            insertion = .opacity
        }
        return .asymmetric(insertion: insertion, removal: removal)
    }
}

// MARK: - Sidebar UI pieces

/// Compact sort-mode picker in the sidebar's Projects header.
struct PCodeSidebarSortControl: View {
    let mode: PCodeSidebarSortMode
    let onSelect: (PCodeSidebarSortMode) -> Void
    @State private var hovering = false

    var body: some View {
        Menu {
            ForEach(PCodeSidebarSortMode.allCases, id: \.self) { option in
                Button {
                    onSelect(option)
                } label: {
                    if option == mode {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(mode == .byStatus ? Color.accentColor : Color.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 24, height: 22)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(
                    mode == .byStatus
                        ? Color.accentColor.opacity(hovering ? 0.18 : 0.11)
                        : Color.primary.opacity(hovering ? 0.10 : 0.0)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(
                    mode == .byStatus ? Color.accentColor.opacity(0.22) : Color.clear,
                    lineWidth: 0.5
                )
        )
        .contentShape(Rectangle())
        .fixedSize()
        .onHover { hovering = $0 }
        .help("Sidebar order: \(mode.title) — \(mode.shortHelp)")
        .accessibilityLabel("Sidebar sort order")
        .accessibilityValue(mode.title)
    }
}

/// Subtle dim divider and label separating conveyor-belt sections inside an active folder.
struct PCodeSidebarStatusSectionHeader: View {
    let section: PCodeSidebarSectionKind
    let count: Int
    let isFirst: Bool

    var body: some View {
        if let title = section.title {
            HStack(spacing: 5) {
                Text(title.uppercased())
                    .font(.system(size: 9, weight: .semibold))
                    .kerning(0.45)
                    .foregroundStyle(labelColor)
                    .lineLimit(1)
                    .fixedSize()
                if section.showsCount, count > 0 {
                    Text("\(count)")
                        .font(.system(size: 9, weight: .medium).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .contentTransition(.numericText())
                        .fixedSize()
                }
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(height: 0.5)
            }
            .padding(.leading, PCodeSidebarLayout.rowPadding)
            .padding(.trailing, 6)
            .padding(.top, isFirst ? 2 : 6)
            .padding(.bottom, 2)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(section.showsCount ? "\(title), \(count)" : title)
        }
    }

    private var labelColor: Color {
        switch section {
        case .needsYou: return Color.accentColor.opacity(0.85)
        case .running: return Color.secondary.opacity(0.85)
        case .inactive, .drafts: return Color.secondary.opacity(0.6)
        }
    }
}

// MARK: - View menu item

/// Adds "Group Sessions by Status" to the View menu so the sort mode is also discoverable
/// and toggleable from the menu bar.
final class PCodeSidebarSortMenu: NSObject, NSMenuItemValidation {
    static let shared = PCodeSidebarSortMenu()
    static let title = "Group Sessions by Status"

    func install(in viewMenu: NSMenu) {
        guard !viewMenu.items.contains(where: { $0.action == #selector(toggleGroupByStatus(_:)) }) else { return }
        let item = NSMenuItem(title: Self.title, action: #selector(toggleGroupByStatus(_:)), keyEquivalent: "")
        item.target = self
        viewMenu.addItem(.separator())
        viewMenu.addItem(item)
    }

    private var workspace: PCodeWorkspace? { PCodeWorkspaceController.existing?.workspace }

    @objc func toggleGroupByStatus(_ sender: Any?) {
        workspace?.toggleSidebarSortMode()
    }

    static func menuState(for mode: PCodeSidebarSortMode) -> NSControl.StateValue {
        mode == .byStatus ? .on : .off
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let workspace else {
            menuItem.state = .off
            return false
        }
        menuItem.state = Self.menuState(for: workspace.sidebarSortMode)
        return true
    }
}
