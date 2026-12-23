import AppKit
import SwiftUI

/// How the sidebar groups sessions: into project folders, status sections, or not at all.
///
/// Raw values predate the Sidebar View menu (`folders` was "Project Folders", `flat` was
/// "Flat List") and stay so saved preferences keep working.
enum PCodeSidebarGroupMode: String, CaseIterable, Equatable {
    /// Needs You, Running, Pinned, Unread, and Idle sections across all projects.
    case status = "flat"
    /// What is left to do, above a folded Done section (`PCodeSessionDone`).
    case todo = "todo"
    /// Project folder sections, each ordered by `PCodeSidebarSortMode`.
    case project = "folders"
    /// One list across all projects, most recent first.
    case none = "none"

    var title: String {
        switch self {
        case .project: return "Projects"
        case .status: return "Status"
        case .todo: return "To Do"
        case .none: return "Recent"
        }
    }

    var shortHelp: String {
        switch self {
        case .project: return "Sessions grouped inside project folders"
        case .status: return "All sessions grouped into Needs You, Running, Pinned, Unread, and Idle"
        case .todo: return "Sessions to work through, with finished ones folded into Done"
        case .none: return "All sessions in one list, most recent first"
        }
    }
}

/// Brings the selected row into view when the list is rebuilt in another grouping.
///
/// Folder rows carry per-transition render ids (`PCodeSidebarTransitionPlanner`), so
/// rather than scroll to a row's `ForEach` id, the selected row alone marks itself
/// with `selectedRowID` on a background, leaving every row's identity alone.
enum PCodeSidebarScrollTarget {
    static let selectedRowID = "PCodeSidebarSelectedRow"

    /// Whether a group-mode change should scroll: the unread filter keeps its own list
    /// across groupings, and with nothing selected there is nothing to reveal.
    static func shouldReveal(unreadFilterOn: Bool, hasSelection: Bool) -> Bool {
        !unreadFilterOn && hasSelection
    }
}

/// Logical sections in the Status view, and the To Do view, which shares Pinned and Running.
enum PCodeSidebarFlatSectionKind: String, Equatable, Hashable, CaseIterable {
    case needsYou
    case running
    case pinned
    case unread
    case idle
    case todo
    case done

    /// Keep folded pins closed on restore and passive status changes. Done stays folded
    /// around the selected row, which it shows anyway.
    func shouldRevealSelection(previousKey: String? = nil) -> Bool {
        switch self {
        case .done: return false
        case .pinned: return previousKey != nil
        default: return true
        }
    }

    /// Whether this section ends in the saved sessions the sidebar loads a page at a time.
    var pagesHistory: Bool { self == .idle || self == .done }

    var title: String {
        switch self {
        case .needsYou: return "Needs You"
        case .running: return "Running"
        case .unread: return "Unread"
        case .pinned: return "Pinned"
        case .idle: return "Idle"
        case .todo: return "To Do"
        case .done: return "Done"
        }
    }
}

/// Shared visual tokens for calmer sidebar styling in both flat and folder modes.
enum PCodeSidebarStyle {
    /// Subtle neutral dark-gray selection pill (Antigravity `#26272B` on dark frame)
    /// that adapts cleanly to light themes instead of saturated accent blue.
    static func selectionFill(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color.white.opacity(0.12)
            : Color.black.opacity(0.1)
    }

    static func hoverFill(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color.white.opacity(0.05)
            : Color.black.opacity(0.045)
    }
}

/// How session rows are ordered inside each sidebar project folder.
enum PCodeSidebarSortMode: String, CaseIterable, Equatable {
    case stable
    /// Conveyor-belt grouping: Pinned -> Inbox -> Running -> Inactive (newest first).
    case byStatus = "status"
    /// Recent activity. Keep the original raw value for saved preferences.
    case classic = "classic"

    static func preference(_ raw: String?) -> Self {
        raw.flatMap(Self.init(rawValue:)) ?? .stable
    }

    var title: String {
        switch self {
        case .stable: return "Stable"
        case .byStatus: return "Status"
        case .classic: return "Recent"
        }
    }

    var shortHelp: String {
        switch self {
        case .stable: return "Pinned, then newest created. Activity never moves a session."
        case .byStatus: return "Pinned, then needs you, unread, running, and idle"
        case .classic: return "Drafts, pinned, then most recent activity"
        }
    }
}

/// Use the same immutable timestamp in the history page and the rendered fork tree.
/// A draft can predate its session.json by hours; only that local creation time needs saving.
struct PCodeProjectSessionOrder {
    struct Key: Comparable {
        let date: Date
        let id: String

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.date == rhs.date ? lhs.id < rhs.id : lhs.date > rhs.date
        }
    }

    private static let defaultsKey = "PCodeWorkspaceDraftCreationDates"
    private let defaults: UserDefaults
    private var draftDates: [String: Date]
    private var orderedIDs: [String]?
    /// Don't make an out-of-page row vanish when read, detached, or no longer running.
    private var surfaced: Set<String> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        draftDates = defaults.dictionary(forKey: Self.defaultsKey) as? [String: Date] ?? [:]
    }

    mutating func bindDraft(_ created: Date, to id: String) {
        guard !id.isEmpty, draftDates[id] == nil else { return }
        draftDates[id] = created
        defaults.set(draftDates, forKey: Self.defaultsKey)
        invalidateHistory()
    }

    private func key(id: String, saved: PCodeSessionInfo?) -> Key {
        // Legacy sessions without creation metadata sort last, never by last update or attach time.
        Key(date: draftDates[id] ?? saved?.createdDate ?? .distantPast, id: id)
    }

    func indices(
        _ rows: [PCodeSidebarRow], history: [String: PCodeSessionInfo], stable: Bool,
        recentActivity: (PCodeSidebarRow) -> Date?
    ) -> [Int] {
        let keys = rows.map { row in
            stable ? key(for: row, history: history)
                : Key(date: recentActivity(row) ?? .distantPast, id: row.key)
        }
        return rows.indices.sorted { keys[$0] < keys[$1] }
    }

    private func key(for row: PCodeSidebarRow, history: [String: PCodeSessionInfo]) -> Key {
        switch row {
        case .pane(let pane):
            guard let id = pane.sessionID, !id.isEmpty else {
                return Key(date: pane.sessionStartedAt, id: pane.id.uuidString)
            }
            return key(id: id, saved: history[id])
        case .recent(let info), .dormant(let info): return key(id: info.id, saved: info)
        case .hosted(let hosted): return key(id: hosted.id, saved: hosted.info)
        }
    }

    /// Skip exceptions only where they overlap the requested page. Older visible
    /// reviews must not increase the number of newly revealed rows.
    func nextLimit(in path: String, history: [String: PCodeSessionInfo], visible: Set<String>,
                   pinned: Set<String>, pageSize: Int) -> Int {
        var limit = 0
        var added = 0
        for id in orderedIDs ?? [] where !pinned.contains(id) && history[id]?.normalizedProjectPath == path {
            limit += 1
            if !visible.contains(id) { added += 1 }
            if added == pageSize { break }
        }
        return limit
    }

    mutating func invalidateHistory() { orderedIDs = nil }

    /// Opening or reading a row must not evict another row from the page. Keep exceptions
    /// in addition to a fixed creation-order page and include ancestors even across its cutoff.
    mutating func page(
        history: [String: PCodeSessionInfo], keep: Set<String>, pinned: Set<String>,
        limits: [String: Int], defaultLimit: Int
    ) -> Set<String> {
        if orderedIDs == nil {
            orderedIDs = history.values.map { key(id: $0.id, saved: $0) }.sorted().map(\.id)
            surfaced = surfaced.filter { history[$0] != nil }
        }
        surfaced.formUnion(keep)
        var visible = surfaced
        var shown: [String: Int] = [:]
        for id in orderedIDs ?? [] where !pinned.contains(id) {
            guard let path = history[id]?.normalizedProjectPath,
                  shown[path, default: 0] < (limits[path] ?? defaultLimit) else { continue }
            shown[path, default: 0] += 1
            visible.insert(id)
        }
        for id in visible {
            var current = history[id]
            while let parent = current?.forkedFrom, let ancestor = history[parent],
                  ancestor.normalizedProjectPath == current?.normalizedProjectPath,
                  visible.insert(parent).inserted {
                current = ancestor
            }
        }
        return visible
    }
}

/// Logical sections inside a project folder when `PCodeSidebarSortMode.byStatus` is active.
enum PCodeSidebarSectionKind: String, Equatable, Hashable, CaseIterable {
    case drafts
    /// Pinned (starred) families, whatever their status, so they never move as turns run.
    case pinned
    case needsYou
    case running
    case inactive
}

/// Whether any `NSMenu` is open. A sidebar row mounts its hover controls (and their
/// … `Menu`) only while hovered, and an open menu takes the hover away from the row,
/// so the row waits for the menu to close before tearing the controls down.
@MainActor
final class PCodeMenuTracking {
    static let shared = PCodeMenuTracking()
    private var depth = 0
    private var waiters: [() -> Void] = []

    private init() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PCodeMenuTracking.shared.depth += 1 }
        }
        center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let tracking = PCodeMenuTracking.shared
                tracking.depth = max(0, tracking.depth - 1)
                guard tracking.depth == 0 else { return }
                // AppKit posts `didEndTrackingNotification` before sending the selected
                // menu item's action; defer teardown by one turn so the action fires first.
                DispatchQueue.main.async {
                    guard tracking.depth == 0 else { return }
                    let waiters = tracking.waiters
                    tracking.waiters.removeAll()
                    waiters.forEach { $0() }
                }
            }
        }
    }

    /// Whether any `NSMenu` is currently open.
    var isMenuOpen: Bool { depth > 0 }

    /// Runs `block` now if no menu is open, otherwise after the last one finishes dispatching.
    func whenNoMenuOpen(_ block: @escaping () -> Void) {
        if depth == 0 { block() } else { waiters.append(block) }
    }
}

/// Pure layout helpers for single-line sidebar session rows.
enum PCodeSidebarRowLayout {
    /// Width of the soft alpha-fade ramp leading into the trailing hover buttons.
    static let rootHoverFadeWidth: CGFloat = 24
    static let nestedHoverFadeWidth: CGFloat = 18
    /// Small clear buffer between the end of the text fade and the first hover button.
    static let hoverOverlayClearance: CGFloat = 4

    /// Normalized gradient stops `(fadeStart, fadeEnd)` in `0...1` for masking a row's
    /// title underneath its trailing hover buttons. Returns `nil` when no mask is needed.
    static func hoverFadeStops(
        contentWidth: CGFloat,
        overlayWidth: CGFloat,
        fadeWidth: CGFloat,
        clearance: CGFloat = hoverOverlayClearance
    ) -> (fadeStart: CGFloat, fadeEnd: CGFloat)? {
        guard contentWidth > 0, overlayWidth > 0 else { return nil }
        let hiddenWidth = overlayWidth + max(0, clearance)
        let transparentStart = max(0, contentWidth - hiddenWidth)
        let opaqueEnd = max(0, transparentStart - max(0, fadeWidth))
        return (
            fadeStart: min(1, opaqueEnd / contentWidth),
            fadeEnd: min(1, transparentStart / contentWidth)
        )
    }

    /// The left status slot is the row's one status mark: a running, waiting or failed
    /// turn shows its activity icon, otherwise an unread response shows the blue dot.
    static func showsUnreadDot(
        activity: PCodeSessionPane.Activity?, unread: Bool, runningCommands: Int = 0
    ) -> Bool {
        unread && runningCommands == 0 && (activity == nil || activity == .idle)
    }

    /// Width of the trailing hover controls before they have been measured: the fixed
    /// buttons only (Mark as Read, Pin, Archive, …). A fork pill or browser globe is
    /// picked up by the measurement a frame later.
    static func estimatedHoverControlsWidth(
        compact: Bool, showsMarkRead: Bool, showsPin: Bool, showsArchive: Bool, showsDone: Bool = false
    ) -> CGFloat {
        let button: CGFloat = compact ? 15 : 16
        let menu: CGFloat = compact ? 14 : 15
        let spacing: CGFloat = compact ? 2 : 3
        let buttons = [showsMarkRead, showsPin, showsArchive, showsDone].filter { $0 }.count
        return menu + CGFloat(buttons) * (button + spacing)
    }

    /// SF Symbol for the unread row's quick Mark as Read hover button.
    static let markReadSymbol = "envelope.open"

    /// Whether a hovered row shows the quick Mark as Read button beside Pin/Archive.
    static func showsMarkReadButton(unread: Bool, hasAction: Bool) -> Bool {
        unread && hasAction
    }
}

/// A queue position, not a copy of the row's live status or unread flag.
struct PCodeSidebarStickyRow: Equatable {
    enum Reason: Int { case waiting, failed, review, unread, running }
    var key: String
    let reason: Reason
    let arrivedAt: Date?

    /// A new request, failure or review may promote the selection. A resolution
    /// or another refresh of the same queue must not move it back down.
    func promoting(to live: Self?) -> Self {
        guard let live, live.key == key, live.reason.rawValue < Reason.unread.rawValue,
              live.reason.rawValue < reason.rawValue else { return self }
        return live
    }
}

/// Pure conveyor-belt bucketing and sorting rules for one folder's sidebar rows.
enum PCodeSidebarGrouping {
    struct Candidate<ID: Hashable> {
        let id: ID
        let key: String
        let sessionID: String?
        let forkedFrom: String?
        let isDraft: Bool
        let isStarred: Bool
        let activity: PCodeSessionPane.Activity
        /// Commands still running; they keep an idle row in `Running`.
        let runningCommands: Int
        let workStatus: PCodeWorkSnapshot.Status?
        var isUnread: Bool
        /// When the row began waiting for user input/approval.
        let waitingSince: Date?
        /// When the row's latest turn finished or failed (queue order in `Inbox`).
        let finishedAt: Date?
        /// When the row started running (start order in `Running`).
        let runningSince: Date?
        /// Most recent response or creation date (newest-first order in `Inactive`).
        let recencyDate: Date?
        /// When the session was created (fixed oldest-first order in `Pinned`).
        let createdDate: Date?
        /// When the session was done, if the To Do view lists it as such.
        var doneDate: Date?

        init(
            id: ID,
            key: String,
            sessionID: String? = nil,
            forkedFrom: String? = nil,
            isDraft: Bool,
            isStarred: Bool,
            activity: PCodeSessionPane.Activity,
            runningCommands: Int = 0,
            workStatus: PCodeWorkSnapshot.Status? = nil,
            isUnread: Bool,
            waitingSince: Date?,
            finishedAt: Date?,
            runningSince: Date?,
            recencyDate: Date?,
            createdDate: Date? = nil
        ) {
            self.id = id
            self.key = key
            self.sessionID = sessionID
            self.forkedFrom = forkedFrom
            self.isDraft = isDraft
            self.isStarred = isStarred
            self.activity = activity
            self.runningCommands = runningCommands
            self.workStatus = workStatus
            self.isUnread = isUnread
            self.waitingSince = waitingSince
            self.finishedAt = finishedAt
            self.runningSince = runningSince
            self.recencyDate = recencyDate
            self.createdDate = createdDate
        }
    }

    struct Section<ID: Hashable>: Equatable {
        let kind: PCodeSidebarSectionKind
        let ids: [ID]
    }

    /// Family-grouped status section where forked parents and descendants always travel together
    /// to their highest-priority section while preserving member tiers.
    struct FamilySection<ID: Hashable>: Equatable {
        let kind: PCodeSidebarSectionKind
        /// Member IDs grouped contiguously by family (families sorted by queue/recency priority,
        /// and members within each family ordered by individual urgency).
        let ids: [ID]
        /// Members whose own status is `.needsYou` or `.running` (kept expanded in active sections).
        let activeIDs: Set<ID>
        /// Per-member urgency tier (`0` waiting, `1` failed/unread/sticky, `2` running, `3` starred, `4` idle).
        let memberTiers: [ID: Int]
    }

    /// Use the same priority and fallback dates to capture a selection and to sort live rows.
    static func sticky(
        forSelectedKey key: String?,
        isDraft: Bool,
        activity: PCodeSessionPane.Activity,
        runningCommands: Int = 0,
        waitingSince: Date?,
        finishedAt: Date?,
        runningSince: Date? = nil,
        recencyDate: Date? = nil,
        workStatus: PCodeWorkSnapshot.Status? = nil,
        isUnread: Bool = false,
        inProject: Bool = false
    ) -> PCodeSidebarStickyRow? {
        guard let key, !key.isEmpty, !isDraft else { return nil }
        let date = finishedAt ?? recencyDate
        switch activity {
        case .running:
            return .init(key: key, reason: .running, arrivedAt: runningSince ?? recencyDate)
        case .waiting:
            return .init(key: key, reason: .waiting, arrivedAt: waitingSince ?? runningSince ?? date)
        case .failed:
            return .init(key: key, reason: .failed, arrivedAt: date)
        case .idle:
            if workStatus?.needsAction == true { return .init(key: key, reason: .review, arrivedAt: date) }
            if runningCommands > 0 { return .init(key: key, reason: .running, arrivedAt: date) }
            // Projects mix unread and actionable items. Exclude shipped work and running checks.
            guard isUnread, !inProject || (workStatus != .done && workStatus?.pendingVerification != true) else { return nil }
            return .init(key: key, reason: .unread, arrivedAt: date)
        }
    }

    /// Shared by Status and project folders. Unread replies sort newest first, like an inbox;
    /// everything blocking on the user sorts longest wait first. Missing dates sort last;
    /// ties keep input order.
    private struct Attention: Comparable {
        let reason: PCodeSidebarStickyRow.Reason
        let date: Date?
        let offset: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.reason != rhs.reason { return lhs.reason.rawValue < rhs.reason.rawValue }
            switch (lhs.date, rhs.date) {
            case (let a?, let b?) where a != b: return lhs.reason == .unread ? a > b : a < b
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }
    }

    private static func placement<ID: Hashable>(
        for candidate: Candidate<ID>, offset: Int, sticky: PCodeSidebarStickyRow?, inProject: Bool
    ) -> Attention? {
        let live = Self.sticky(
            forSelectedKey: candidate.key, isDraft: candidate.isDraft, activity: candidate.activity,
            runningCommands: candidate.runningCommands,
            waitingSince: candidate.waitingSince, finishedAt: candidate.finishedAt,
            runningSince: candidate.runningSince, recencyDate: candidate.recencyDate,
            workStatus: candidate.workStatus, isUnread: candidate.isUnread, inProject: inProject
        )
        let position = sticky?.key == candidate.key ? sticky?.promoting(to: live) : live
        return position.map { Attention(reason: $0.reason, date: $0.arrivedAt, offset: offset) }
    }

    private struct ClassifiedCandidate {
        let offset: Int
        let section: PCodeSidebarSectionKind
        let attention: Attention?
        let runningDate: Date?
        let isStarred: Bool
        let recencyDate: Date?
        let memberTier: Int
    }

    /// Partition and sort a folder's rows into non-empty conveyor-belt sections, keeping fork
    /// families together so parent/child relationships stay clear as either side changes state:
    /// 1. `drafts`: blank new panes (preserves input order)
    /// 2. `pinned`: families with any starred member, whatever their status (oldest created
    ///    first, so pinned rows hold still while turns start and finish)
    /// 3. `needsYou`: families with any waiting/failed/unread/sticky member (oldest first within
    ///    each reason, except unread: newest first)
    /// 4. `running`: families with any running member (oldest start first)
    /// 5. `inactive`: remaining families (newest activity across the family first)
    static func familySections<ID: Hashable>(
        _ candidates: [Candidate<ID>],
        sticky: PCodeSidebarStickyRow? = nil
    ) -> [FamilySection<ID>] {
        guard !candidates.isEmpty else { return [] }

        let classified: [ClassifiedCandidate] = candidates.enumerated().map { offset, candidate in
            if candidate.isDraft {
                return ClassifiedCandidate(
                    offset: offset, section: .drafts, attention: nil, runningDate: nil, isStarred: false,
                    recencyDate: nil, memberTier: -1
                )
            }
            let position = placement(for: candidate, offset: offset, sticky: sticky, inProject: true)
            if let priority = position, priority.reason != .running {
                return ClassifiedCandidate(
                    offset: offset, section: .needsYou, attention: priority,
                    runningDate: nil, isStarred: candidate.isStarred,
                    recencyDate: candidate.recencyDate, memberTier: priority.reason == .waiting ? 0 : 1
                )
            }
            if position?.reason == .running {
                return ClassifiedCandidate(
                    offset: offset, section: .running, attention: nil,
                    runningDate: position?.date,
                    isStarred: candidate.isStarred,
                    recencyDate: candidate.recencyDate, memberTier: 2
                )
            }

            return ClassifiedCandidate(
                offset: offset, section: .inactive, attention: nil, runningDate: nil, isStarred: candidate.isStarred,
                recencyDate: candidate.recencyDate,
                memberTier: candidate.isStarred ? 3 : 4
            )
        }

        // Link non-draft candidates into cycle-free fork families.
        var indexBySessionID: [String: Int] = [:]
        for (idx, candidate) in candidates.enumerated() where !candidate.isDraft {
            if let sid = candidate.sessionID, !sid.isEmpty, indexBySessionID[sid] == nil {
                indexBySessionID[sid] = idx
            }
        }
        var parentIndex: [Int?] = Array(repeating: nil, count: candidates.count)
        for (idx, candidate) in candidates.enumerated() where !candidate.isDraft {
            guard let parentSID = candidate.forkedFrom, !parentSID.isEmpty,
                  let pIdx = indexBySessionID[parentSID],
                  pIdx != idx
            else { continue }
            parentIndex[idx] = pIdx
        }
        var visitState = Array(repeating: 0, count: candidates.count) // 0 unvisited, 1 visiting, 2 done
        for idx in candidates.indices where visitState[idx] == 0 {
            var path: [Int] = []
            var pathIndex: [Int: Int] = [:]
            var cur: Int? = idx
            while let node = cur {
                if visitState[node] == 2 { break }
                if pathIndex[node] != nil {
                    if let backEdge = path.last {
                        parentIndex[backEdge] = nil
                    }
                    break
                }
                pathIndex[node] = path.count
                path.append(node)
                visitState[node] = 1
                cur = parentIndex[node]
            }
            for node in path {
                visitState[node] = 2
            }
        }

        func rootIndex(of idx: Int) -> Int {
            var cur = idx
            while let p = parentIndex[cur] {
                cur = p
            }
            return cur
        }

        var familyOrder: [Int] = []
        var familyMembers: [Int: [Int]] = [:]
        for idx in candidates.indices {
            let root = rootIndex(of: idx)
            if familyMembers[root] == nil {
                familyOrder.append(root)
            }
            familyMembers[root, default: []].append(idx)
        }

        func compareMembers(_ lhsIdx: Int, _ rhsIdx: Int) -> Bool {
            let lhs = classified[lhsIdx]
            let rhs = classified[rhsIdx]
            if lhs.memberTier != rhs.memberTier { return lhs.memberTier < rhs.memberTier }
            if let a = lhs.attention, let b = rhs.attention { return a < b }
            switch lhs.memberTier {
            case 2:
                switch (lhs.runningDate, rhs.runningDate) {
                case (let a?, let b?) where a != b: return a < b
                case (.some, nil): return true
                case (nil, .some): return false
                default: return lhs.offset < rhs.offset
                }
            case 3, 4:
                switch (lhs.recencyDate, rhs.recencyDate) {
                case (let a?, let b?) where a != b: return a > b
                case (.some, nil): return true
                case (nil, .some): return false
                default: return lhs.offset < rhs.offset
                }
            default:
                return lhs.offset < rhs.offset
            }
        }

        var drafts: [(members: [Int], offset: Int)] = []
        var pinned: [(members: [Int], date: Date?, offset: Int)] = []
        var needsYou: [(members: [Int], priority: Attention)] = []
        var running: [(members: [Int], date: Date?, offset: Int)] = []
        var inactive: [(members: [Int], date: Date?, offset: Int)] = []

        for root in familyOrder {
            let members = (familyMembers[root] ?? [root]).sorted(by: compareMembers)
            if classified[root].section == .drafts {
                drafts.append((members, classified[root].offset))
                continue
            }
            if members.contains(where: { classified[$0].isStarred }) {
                let minOffset = members.map { classified[$0].offset }.min() ?? root
                pinned.append((members, candidates[root].createdDate, minOffset))
                continue
            }
            // Members are sorted by urgency, so the first sets the family's priority.
            if let first = members.first, let priority = classified[first].attention {
                needsYou.append((members, priority))
                continue
            }
            let runningMembers = members.filter { classified[$0].section == .running }
            if !runningMembers.isEmpty {
                let earliestDate = runningMembers.compactMap { classified[$0].runningDate }.min()
                let minOffset = runningMembers.map { classified[$0].offset }.min() ?? root
                running.append((members, earliestDate, minOffset))
                continue
            }
            let latestDate = members.compactMap { classified[$0].recencyDate }.max()
            let minOffset = members.map { classified[$0].offset }.min() ?? root
            inactive.append((members, latestDate, minOffset))
        }

        pinned.sort { lhs, rhs in
            switch (lhs.date, rhs.date) {
            case (let a?, let b?) where a != b: return a < b
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }

        needsYou.sort { $0.priority < $1.priority }

        running.sort { lhs, rhs in
            switch (lhs.date, rhs.date) {
            case (let a?, let b?) where a != b: return a < b
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }

        inactive.sort { lhs, rhs in
            switch (lhs.date, rhs.date) {
            case (let a?, let b?) where a != b: return a > b
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }

        func makeSection(kind: PCodeSidebarSectionKind, groups: [[Int]]) -> FamilySection<ID> {
            var ids: [ID] = []
            var activeIDs: Set<ID> = []
            var memberTiers: [ID: Int] = [:]
            for members in groups {
                for idx in members {
                    let id = candidates[idx].id
                    let info = classified[idx]
                    ids.append(id)
                    if info.section == .needsYou || info.section == .running {
                        // Selection itself keeps a quiet fork visible; it doesn't make it active.
                        if candidates[idx].key != sticky?.key ||
                            placement(for: candidates[idx], offset: idx, sticky: nil, inProject: true) != nil {
                            activeIDs.insert(id)
                        }
                    }
                    memberTiers[id] = info.memberTier
                }
            }
            return FamilySection(
                kind: kind,
                ids: ids,
                activeIDs: activeIDs,
                memberTiers: memberTiers
            )
        }

        var result: [FamilySection<ID>] = []
        if !drafts.isEmpty { result.append(makeSection(kind: .drafts, groups: drafts.map(\.members))) }
        if !pinned.isEmpty { result.append(makeSection(kind: .pinned, groups: pinned.map(\.members))) }
        if !needsYou.isEmpty { result.append(makeSection(kind: .needsYou, groups: needsYou.map(\.members))) }
        if !running.isEmpty { result.append(makeSection(kind: .running, groups: running.map(\.members))) }
        if !inactive.isEmpty { result.append(makeSection(kind: .inactive, groups: inactive.map(\.members))) }
        return result
    }

    /// Partition and sort a folder's rows into non-empty conveyor-belt sections:
    /// 1. `drafts`: blank new panes (preserves input order)
    /// 2. `pinned`: starred rows whatever their status, oldest created first
    /// 3. `needsYou`: oldest first within each reason, except unread: newest first
    /// 4. `running`: actively running turns, oldest start first
    /// 5. `inactive`: everything else newest first
    static func sections<ID: Hashable>(
        _ candidates: [Candidate<ID>],
        sticky: PCodeSidebarStickyRow? = nil
    ) -> [Section<ID>] {
        familySections(candidates, sticky: sticky).map { Section(kind: $0.kind, ids: $0.ids) }
    }

    struct FlatSection<ID: Hashable>: Equatable {
        let kind: PCodeSidebarFlatSectionKind
        let ids: [ID]
        var countAdjustment = 0
        var liveCount: Int { ids.count + countAdjustment }
    }

    /// Active status takes precedence over pins. Pinned and Idle each sort by recency,
    /// with drafts first in Idle.
    static func flatSections<ID: Hashable>(
        _ candidates: [Candidate<ID>],
        sticky: PCodeSidebarStickyRow? = nil
    ) -> [FlatSection<ID>] {
        guard !candidates.isEmpty else { return [] }

        var attentionEntries: [(priority: Attention, id: ID)] = []
        var runningEntries: [(offset: Int, date: Date?, id: ID)] = []
        var idleEntries: [(offset: Int, isDraft: Bool, isStarred: Bool, date: Date?, id: ID)] = []

        for (offset, candidate) in candidates.enumerated() {
            if candidate.isDraft {
                idleEntries.append((offset, true, false, candidate.recencyDate, candidate.id))
                continue
            }
            if let priority = placement(for: candidate, offset: offset, sticky: sticky, inProject: false),
               priority.reason != .unread || !candidate.isStarred {
                if priority.reason == .running {
                    runningEntries.append((offset, priority.date, candidate.id))
                } else {
                    attentionEntries.append((priority, candidate.id))
                }
                continue
            }
            let date = candidate.recencyDate ?? candidate.finishedAt
            idleEntries.append((offset, false, candidate.isStarred, date, candidate.id))
        }

        attentionEntries.sort { $0.priority < $1.priority }
        runningEntries.sort { lhs, rhs in
            switch (lhs.date, rhs.date) {
            case let (l?, r?) where l != r: return l < r
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }

        // Sort once before splitting out pins.
        idleEntries.sort { lhs, rhs in
            if lhs.isDraft != rhs.isDraft { return lhs.isDraft }
            switch (lhs.date, rhs.date) {
            case let (l?, r?) where l != r: return l > r
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }

        var result: [FlatSection<ID>] = []
        let needsYou = attentionEntries.prefix { $0.priority.reason != .unread }
        let unread = attentionEntries.dropFirst(needsYou.count)
        if !needsYou.isEmpty {
            result.append(FlatSection(kind: .needsYou, ids: needsYou.map(\.id)))
        }
        if !runningEntries.isEmpty {
            result.append(FlatSection(kind: .running, ids: runningEntries.map(\.id)))
        }
        let pinned = idleEntries.filter(\.isStarred).map(\.id)
        let idle = idleEntries.filter { !$0.isStarred }.map(\.id)
        if !pinned.isEmpty {
            result.append(FlatSection(kind: .pinned, ids: pinned))
        }
        if !unread.isEmpty {
            result.append(FlatSection(kind: .unread, ids: unread.map(\.id)))
        }
        if !idle.isEmpty {
            result.append(FlatSection(kind: .idle, ids: idle))
        }
        // Only the selected row can be displayed outside its live section. Reclassify
        // just that row for header counts, never for pagination or navigation.
        if let sticky, let row = candidates.first(where: { $0.key == sticky.key }),
           let live = flatSections([row]).first?.kind,
           let shown = result.firstIndex(where: { $0.ids.contains(row.id) }), result[shown].kind != live {
            result[shown].countAdjustment = -1
            if let target = result.firstIndex(where: { $0.kind == live }) { result[target].countAdjustment = 1 }
        }
        return result
    }

    /// The To Do view: Pinned, To Do (whatever needs the user first, then drafts and the
    /// rest by recency), Running, and Done, last done first. Reading a reply doesn't move
    /// its row, so unread isn't a queue here. To Do is always there, even when empty.
    static func todoSections<ID: Hashable>(
        _ candidates: [Candidate<ID>],
        sticky: PCodeSidebarStickyRow? = nil
    ) -> [FlatSection<ID>] {
        let open = candidates.filter { $0.doneDate == nil }.map { candidate in
            var candidate = candidate
            candidate.isUnread = false
            return candidate
        }
        let queues = flatSections(open, sticky: sticky?.reason == .unread ? nil : sticky)
        let todo = queues.filter { $0.kind == .needsYou || $0.kind == .idle }
        var done: [(offset: Int, date: Date, id: ID)] = []
        for (offset, candidate) in candidates.enumerated() {
            if let date = candidate.doneDate { done.append((offset, date, candidate.id)) }
        }
        done.sort { $0.date == $1.date ? $0.offset < $1.offset : $0.date > $1.date }

        var result = queues.filter { $0.kind == .pinned }
        result.append(FlatSection(
            kind: .todo, ids: todo.flatMap(\.ids), countAdjustment: todo.reduce(0) { $0 + $1.countAdjustment }))
        result += queues.filter { $0.kind == .running }
        if !done.isEmpty { result.append(FlatSection(kind: .done, ids: done.map(\.id))) }
        return result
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

/// One visual item inside a folder's `ForEach`. Sections carry no header rows: status
/// marks (pin, spinner, waiting and unread dots) already say which section a row is in,
/// and a label would wrongly suggest a pinned row can't also need you.
enum PCodeSidebarFolderItem: Identifiable {
    case row(PCodeSidebarForkTree.Entry, section: PCodeSidebarSectionKind? = nil)
    case quietForksToggle(PCodeSidebarForkTree.QuietToggle, section: PCodeSidebarSectionKind)

    var id: String {
        switch self {
        case .row(let entry, _): return entry.id
        case .quietForksToggle(let toggle, _): return "quiet-forks-\(toggle.parentSessionID)"
        }
    }

    /// Logical order key stable across `.recent`/`.dormant`/`.hosted` -> `.pane` waking so
    /// clicking an inactive session in place snaps selection immediately without re-animating.
    var orderKey: String {
        switch self {
        case .row(let entry, _): return entry.row.key
        case .quietForksToggle(let toggle, _): return "quiet-forks-\(toggle.parentSessionID)"
        }
    }

    var rowEntry: PCodeSidebarForkTree.Entry? {
        if case .row(let entry, _) = self { return entry }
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
    /// Optional open-pane identity so a blank draft pane binding its first `sessionID`
    /// (`p:<uuid>` -> `s:<id>`) stays anchored instead of flashing out and back in.
    var paneID: UUID? = nil
}

/// Pure, deterministic, zero-delay planner for sidebar row transition identities.
///
/// Rows that stay in relative order (including an `Inbox` row settling into `Idle` at the
/// same relative row position, or a row shifting only because another
/// row jumped past it) keep their SwiftUI identity and glide smoothly. Rows that relocate
/// across other rows (such as `Inbox` -> `Idle` past `Running` or newer `Idle` sessions,
/// or starring/unstarring across >= 2 rows within a section) receive a bumped render ID so the
/// old slot tucks away cleanly and the new slot settles in without colliding text.
struct PCodeSidebarTransitionPlanner {
    struct ResolvedRow: Equatable {
        let renderID: String
        let arrivalDirection: PCodeSidebarArrivalDirection
    }

    private(set) var lastRows: [PCodeSidebarRowIdentitySnapshot]?
    private(set) var lastReduceMotion = false
    private(set) var generations: [String: Int] = [:]
    private(set) var arrivalDirections: [String: PCodeSidebarArrivalDirection] = [:]
    /// Keeps the original render key for a pane across `p:<uuid>` -> `s:<id>` rebinding so
    /// SwiftUI does not tear down the row when a blank draft sends its first prompt.
    private var stableRenderKeys: [String: String] = [:]
    private var cachedResolved: [String: ResolvedRow] = [:]

    /// Resolve stable or bumped render IDs for `rows`. Cached and idempotent when `rows` and
    /// `reduceMotion` match the previous call so repeated SwiftUI `body` passes do no work.
    mutating func resolve(
        _ rows: [PCodeSidebarRowIdentitySnapshot],
        reduceMotion: Bool = false
    ) -> [String: ResolvedRow] {
        let normalized = Self.deduplicated(rows)
        if lastRows == normalized && lastReduceMotion == reduceMotion {
            return cachedResolved
        }

        if let prev = lastRows {
            applyTransition(from: prev, to: normalized, reduceMotion: reduceMotion)
        } else {
            generations.removeAll(keepingCapacity: true)
            arrivalDirections.removeAll(keepingCapacity: true)
            stableRenderKeys.removeAll(keepingCapacity: true)
            for row in normalized {
                generations[row.rowID] = 0
                arrivalDirections[row.rowID] = .neutral
                stableRenderKeys[row.rowID] = row.rowID
            }
        }
        lastRows = normalized
        lastReduceMotion = reduceMotion

        var result: [String: ResolvedRow] = [:]
        result.reserveCapacity(normalized.count)
        for row in normalized {
            let gen = generations[row.rowID, default: 0]
            let base = stableRenderKeys[row.rowID] ?? row.rowID
            result[row.rowID] = ResolvedRow(
                renderID: "\(base)#\(gen)",
                arrivalDirection: arrivalDirections[row.rowID] ?? .neutral
            )
        }
        cachedResolved = result
        return result
    }

    /// Deduplicate defensive caller inputs by `rowID` (keeping first occurrence) so dictionary
    /// lookups and generation bumps never collide.
    private static func deduplicated(
        _ rows: [PCodeSidebarRowIdentitySnapshot]
    ) -> [PCodeSidebarRowIdentitySnapshot] {
        var seen: Set<String> = []
        seen.reserveCapacity(rows.count)
        return rows.filter { seen.insert($0.rowID).inserted }
    }

    private mutating func applyTransition(
        from prev: [PCodeSidebarRowIdentitySnapshot],
        to next: [PCodeSidebarRowIdentitySnapshot],
        reduceMotion: Bool
    ) {
        let nextIDs = Set(next.map(\.rowID))
        let prevIDs = Set(prev.map(\.rowID))

        // Detect blank-draft pane rebinding (`p:<uuid>` -> `s:<id>`): same `paneID` disappeared
        // under its old `rowID` and reappeared under its new `rowID`. Remap state in place so
        // the row stays anchored instead of flashing out and back in.
        var prevUnmatchedByPaneID: [UUID: String] = [:]
        for row in prev where !nextIDs.contains(row.rowID) {
            if let paneID = row.paneID {
                prevUnmatchedByPaneID[paneID] = row.rowID
            }
        }
        var reboundOldToNew: [String: String] = [:]
        for row in next where !prevIDs.contains(row.rowID) {
            if let paneID = row.paneID, let oldID = prevUnmatchedByPaneID[paneID] {
                reboundOldToNew[oldID] = row.rowID
                if let gen = generations.removeValue(forKey: oldID) {
                    generations[row.rowID] = gen
                }
                if let stableKey = stableRenderKeys.removeValue(forKey: oldID) {
                    stableRenderKeys[row.rowID] = stableKey
                }
                arrivalDirections.removeValue(forKey: oldID)
            }
        }

        let canonicalPrev: [PCodeSidebarRowIdentitySnapshot] = prev.map { row in
            guard let newID = reboundOldToNew[row.rowID] else { return row }
            return PCodeSidebarRowIdentitySnapshot(rowID: newID, section: row.section, paneID: row.paneID)
        }
        let canonicalPrevIDs = Set(canonicalPrev.map(\.rowID))

        generations = generations.filter { nextIDs.contains($0.key) }
        arrivalDirections = arrivalDirections.filter { nextIDs.contains($0.key) }
        stableRenderKeys = stableRenderKeys.filter { nextIDs.contains($0.key) }

        if reduceMotion {
            for row in next {
                if generations[row.rowID] == nil { generations[row.rowID] = 0 }
                if stableRenderKeys[row.rowID] == nil { stableRenderKeys[row.rowID] = row.rowID }
                arrivalDirections[row.rowID] = .neutral
            }
            return
        }

        let prevSurviving = canonicalPrev.filter { nextIDs.contains($0.rowID) }
        let nextSurviving = next.filter { canonicalPrevIDs.contains($0.rowID) }

        var prevIndexByID: [String: Int] = [:]
        var prevSectionByID: [String: PCodeSidebarSectionKind?] = [:]
        prevIndexByID.reserveCapacity(prevSurviving.count)
        prevSectionByID.reserveCapacity(prevSurviving.count)
        for (idx, row) in prevSurviving.enumerated() {
            prevIndexByID[row.rowID] = idx
            prevSectionByID[row.rowID] = row.section
        }

        var nextIndexByID: [String: Int] = [:]
        nextIndexByID.reserveCapacity(nextSurviving.count)
        for (idx, row) in nextSurviving.enumerated() {
            nextIndexByID[row.rowID] = idx
        }

        // Partition surviving rows into those that stayed in their section vs changed section.
        let sameSectionRows: [(id: String, prevIdx: Int, nextIdx: Int)] = nextSurviving.enumerated().compactMap { nextIdx, row in
            guard let prevIdx = prevIndexByID[row.rowID],
                  prevSectionByID[row.rowID] == row.section
            else { return nil }
            return (row.rowID, prevIdx, nextIdx)
        }
        let sameSectionBackboneIDs = Self.longestIncreasingIDs(
            sameSectionRows.map { ($0.id, $0.prevIdx) }
        )
        let allBackboneIDs: Set<String> = sameSectionRows.isEmpty
            ? Self.longestIncreasingIDs(nextSurviving.compactMap { row in
                prevIndexByID[row.rowID].map { (row.rowID, $0) }
            })
            : []

        // Section-local indices among rows that stayed in the same section, so cross-section
        // moves above or below cannot inflate a 1-slot same-section swap into a >= 2 jump.
        let nextSectionByID = Dictionary(uniqueKeysWithValues: nextSurviving.map { ($0.rowID, $0.section) })
        var sectionPrevLocalIdx: [String: Int] = [:]
        var sectionPrevCounts: [PCodeSidebarSectionKind?: Int] = [:]
        for row in prevSurviving where nextSectionByID[row.rowID] == row.section {
            let local = sectionPrevCounts[row.section, default: 0]
            sectionPrevLocalIdx[row.rowID] = local
            sectionPrevCounts[row.section] = local + 1
        }
        var sectionNextLocalIdx: [String: Int] = [:]
        var sectionNextCounts: [PCodeSidebarSectionKind?: Int] = [:]
        for row in nextSurviving where prevSectionByID[row.rowID] == row.section {
            let local = sectionNextCounts[row.section, default: 0]
            sectionNextLocalIdx[row.rowID] = local
            sectionNextCounts[row.section] = local + 1
        }

        for (nextIdx, row) in nextSurviving.enumerated() {
            guard let prevIdx = prevIndexByID[row.rowID] else { continue }
            let sectionChanged = prevSectionByID[row.rowID] != row.section
            let relocated: Bool
            if sectionChanged {
                if sameSectionRows.isEmpty {
                    // Every row changed section (e.g. toggling classic <-> byStatus): keep the
                    // longest in-order backbone anchored and relocate only rows that jumped past it.
                    relocated = !allBackboneIDs.contains(row.rowID)
                } else {
                    // Relocate iff this row actually crossed past at least one stationary-section row.
                    relocated = sameSectionRows.contains { anchor in
                        (prevIdx < anchor.prevIdx) != (nextIdx < anchor.nextIdx)
                    }
                }
            } else {
                let localPrev = sectionPrevLocalIdx[row.rowID] ?? prevIdx
                let localNext = sectionNextLocalIdx[row.rowID] ?? nextIdx
                relocated = !sameSectionBackboneIDs.contains(row.rowID) && abs(localNext - localPrev) >= 2
            }
            if relocated {
                generations[row.rowID, default: 0] += 1
                arrivalDirections[row.rowID] = nextIdx > prevIdx ? .fromAbove : .fromBelow
            } else {
                arrivalDirections[row.rowID] = .neutral
            }
        }

        for row in next where !canonicalPrevIDs.contains(row.rowID) {
            generations[row.rowID] = generations[row.rowID] ?? 0
            stableRenderKeys[row.rowID] = stableRenderKeys[row.rowID] ?? row.rowID
            arrivalDirections[row.rowID] = .neutral
        }
    }

    private static func longestIncreasingIDs(
        _ items: [(id: String, prevIdx: Int)]
    ) -> Set<String> {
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

/// Reference wrapper held via `@StateObject` inside the mounted folder rows view so row
/// transition IDs resolve synchronously during `body` without a 1-frame-late layout pass,
/// and automatically reset when a folder collapses or remounts.
final class PCodeSidebarFolderTransitionState: ObservableObject {
    struct RenderItem: Identifiable {
        let id: String
        let item: PCodeSidebarFolderItem
        let arrivalDirection: PCodeSidebarArrivalDirection
    }

    private var planner = PCodeSidebarTransitionPlanner()

    func resolve(
        _ items: [PCodeSidebarFolderItem],
        reduceMotion: Bool = false
    ) -> [RenderItem] {
        var seenKeys: Set<String> = []
        seenKeys.reserveCapacity(items.count)
        var stableKeyByItemIndex: [Int: String] = [:]
        var snapshots: [PCodeSidebarRowIdentitySnapshot] = []
        snapshots.reserveCapacity(items.count)

        for (index, item) in items.enumerated() {
            switch item {
            case .row(let entry, let section):
                let key: String
                if seenKeys.insert(entry.row.key).inserted {
                    key = entry.row.key
                } else if seenKeys.insert(entry.id).inserted {
                    key = entry.id
                } else {
                    let fallback = "\(entry.id)#dup\(index)"
                    seenKeys.insert(fallback)
                    key = fallback
                }
                let paneID: UUID?
                if case .pane(let pane) = entry.row {
                    paneID = pane.id
                } else {
                    paneID = nil
                }
                stableKeyByItemIndex[index] = key
                snapshots.append(PCodeSidebarRowIdentitySnapshot(rowID: key, section: section, paneID: paneID))
            case .quietForksToggle(_, let section):
                let rawKey = item.orderKey
                let key: String
                if seenKeys.insert(rawKey).inserted {
                    key = rawKey
                } else {
                    let fallback = "\(rawKey)#dup\(index)"
                    seenKeys.insert(fallback)
                    key = fallback
                }
                stableKeyByItemIndex[index] = key
                snapshots.append(PCodeSidebarRowIdentitySnapshot(rowID: key, section: section, paneID: nil))
            }
        }

        let resolved = planner.resolve(snapshots, reduceMotion: reduceMotion)
        return items.enumerated().map { index, item in
            let key = stableKeyByItemIndex[index] ?? item.id
            let plan = resolved[key]
            return RenderItem(
                id: plan?.renderID ?? key,
                item: item,
                arrivalDirection: plan?.arrivalDirection ?? .neutral
            )
        }
    }
}

/// Transaction-aware fade/offset/scale transition for relocating sidebar rows.
///
/// Unlike `AnyTransition.animation(_:)`, which forces an animation even during non-animated
/// mounts/unmounts (expanding a collapsed folder, toggling the Unread filter, starting a
/// folder-height drag), this checks `transaction.animation != nil` so non-animated structural
/// changes snap instantaneously while animated reorders use tailored fast-exit / settled-enter
/// timing without altering surviving siblings' spring.
private struct PCodeSidebarTransactionTransition: Transition {
    let enterOffsetY: CGFloat
    let exitOffsetY: CGFloat
    let enterScale: CGFloat
    let exitScale: CGFloat
    let enterAnimation: Animation?
    let exitAnimation: Animation?

    func body(content: Content, phase: TransitionPhase) -> some View {
        let offsetY: CGFloat
        let scale: CGFloat
        switch phase {
        case .willAppear:
            offsetY = enterOffsetY
            scale = enterScale
        case .identity:
            offsetY = 0
            scale = 1
        case .didDisappear:
            offsetY = exitOffsetY
            scale = exitScale
        }
        return content
            .opacity(phase.isIdentity ? 1 : 0)
            .offset(y: offsetY)
            .scaleEffect(scale)
            .transaction(value: phase) { tx in
                guard tx.animation != nil else { return }
                switch phase {
                case .identity:
                    if let enterAnimation { tx.animation = enterAnimation }
                case .didDisappear:
                    if let exitAnimation { tx.animation = exitAnimation }
                case .willAppear:
                    break
                }
            }
    }
}

/// Coordinated timing and transitions for sidebar status-group reorders.
enum PCodeSidebarMotion {
    /// Crisp, critically-damped spring: immediate launch with smooth landing and zero bounce.
    static var reorder: Animation {
        .snappy(duration: PCodeMotion.scaled(PCodeMotion.listReorderDuration), extraBounce: 0)
    }

    /// A started backlog task gliding up into its new session row; a touch slower than a
    /// reorder since it usually travels across the whole folder.
    static var taskLaunchAnimation: Animation {
        .smooth(duration: PCodeMotion.scaled(0.38), extraBounce: 0)
    }

    /// Relocating rows tuck cleanly out of their old section before surviving rows reach the
    /// vacated space, then settle gently into their destination slot in sync with the spring.
    static func rowTransition(
        section: PCodeSidebarSectionKind?,
        arrivalDirection: PCodeSidebarArrivalDirection,
        reduceMotion: Bool
    ) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        // Only `Inbox` has a single unambiguous exit direction (downward to Running/Idle);
        // other sections can exit either up or down (e.g. unstarring at the top of Idle).
        let exitOffsetY: CGFloat = section == .needsYou ? 5 : 0
        let enterOffsetY: CGFloat
        let enterScale: CGFloat
        let enterAnimation: Animation?
        switch arrivalDirection {
        case .fromAbove:
            enterOffsetY = -5
            enterScale = 0.985
            enterAnimation = .easeOut(duration: PCodeMotion.scaled(0.125)).delay(PCodeMotion.scaled(0.03))
        case .fromBelow:
            enterOffsetY = 5
            enterScale = 0.985
            enterAnimation = .easeOut(duration: PCodeMotion.scaled(0.125)).delay(PCodeMotion.scaled(0.03))
        case .neutral:
            enterOffsetY = 0
            enterScale = 1
            enterAnimation = nil
        }
        return AnyTransition(PCodeSidebarTransactionTransition(
            enterOffsetY: enterOffsetY,
            exitOffsetY: exitOffsetY,
            enterScale: enterScale,
            exitScale: 0.985,
            enterAnimation: enterAnimation,
            exitAnimation: .easeOut(duration: PCodeMotion.scaled(0.065))
        ))
    }
}

// MARK: - Sidebar UI pieces

/// Shared geometry for the full-width action rows at the top of the sidebar
/// (New Conversation, Conductor), so their icons, labels and edges line up.
enum PCodeSidebarActionRow {
    static let height: CGFloat = 28
    static let horizontalPadding: CGFloat = 8
    static let cornerRadius: CGFloat = 7
    static let iconWidth: CGFloat = 16
    static let iconFont = Font.system(size: 12, weight: .medium)
    static let labelFont = Font.system(size: 12.5, weight: .medium)

    /// Fixed-width icon column so glyphs of different widths start the label at the same x.
    static func icon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(iconFont)
            .foregroundStyle(Color.primary.opacity(0.82))
            .frame(width: iconWidth)
    }
}

/// One shape and fill scale for the sidebar action rows. Rows rest unfilled: in the
/// sidebar a resting fill means "you are here", so only `active` (a toggle that is on)
/// gets one; hover and press add a transient fill.
struct PCodeSidebarActionRowStyle: ButtonStyle {
    var active = false

    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration, active: active)
    }

    private struct Row: View {
        let configuration: Configuration
        let active: Bool
        @State private var hovering = false
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: PCodeSidebarActionRow.cornerRadius, style: .continuous)
            configuration.label
                .padding(.horizontal, PCodeSidebarActionRow.horizontalPadding)
                .frame(maxWidth: .infinity)
                .frame(height: PCodeSidebarActionRow.height)
                .background {
                    ZStack {
                        if active { Color.accentColor.opacity(0.16) }
                        fill
                    }
                    .clipShape(shape)
                }
                .contentShape(shape)
                .opacity(enabled ? 1 : 0.4)
                .onHover { hovering = $0 }
        }

        private var fill: Color {
            let base: Color = colorScheme == .dark ? .white : .black
            if !enabled { return .clear }
            if configuration.isPressed { return base.opacity(colorScheme == .dark ? 0.13 : 0.11) }
            if hovering { return base.opacity(colorScheme == .dark ? 0.095 : 0.08) }
            return .clear
        }
    }
}

/// Full-width `+ New Conversation` button pinned at the top of the sidebar.
/// `project` names where ⌘N will start the session, so the target is never a guess;
/// nil means no session is selected and ⌘N falls back to choosing a project.
/// The label never truncates: the project name shrinks first and drops out entirely
/// when the sidebar is too narrow to show a useful part of it. The ⌘N hint always
/// holds its space and only appears on hover, so hovering never shifts the name.
struct PCodeSidebarNewConversationButton: View {
    let workspace: PCodeWorkspace
    var project: String? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                PCodeSidebarActionRow.icon("plus")
                Text("New Conversation")
                    .font(PCodeSidebarActionRow.labelFont)
                    .foregroundStyle(Color.primary.opacity(0.9))
                    .fixedSize()
                    .quickBadge(.quick(.newSession), in: workspace)
                Spacer(minLength: 4)
                if let project {
                    // Full name if it fits, else a middle-truncated one at least 40pt
                    // wide, else nothing: a bare "…" tells the reader nothing.
                    ViewThatFits(in: .horizontal) {
                        projectText(project).fixedSize()
                        projectText(project)
                            .frame(minWidth: 40, idealWidth: 40, maxWidth: .infinity, alignment: .trailing)
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    Text("⌘N")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                        .opacity(hovering ? 1 : 0)
                    Color.clear.frame(width: 0, height: 0)
                }
                .accessibilityHidden(true)
            }
        }
        .buttonStyle(PCodeSidebarActionRowStyle())
        .onHover { hovering = $0 }
        .help(project.map { "New conversation in \($0) (⌘N)" } ?? "Choose a project for a new conversation (⌘N)")
        .accessibilityLabel(project.map { "New Conversation in \($0 == "~" ? "Home" : $0)" } ?? "New Conversation")
        .accessibilityHint("Command N")
    }

    private func projectText(_ project: String) -> some View {
        Text(project)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

/// The sidebar header's view options: Sidebar View, plus Sort Within Projects when grouped by project
/// (status and ungrouped lists set their own order).
struct PCodeSidebarSortControl: View {
    let groupMode: PCodeSidebarGroupMode
    let sortMode: PCodeSidebarSortMode
    @Binding var unreadOnly: Bool
    @Binding var hideInactive: Bool
    @Binding var doneAfterDays: Int
    let unreadCount: Int
    let onSelectGroup: (PCodeSidebarGroupMode) -> Void
    let onSelectSort: (PCodeSidebarSortMode) -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Menu {
            Toggle("Unread Only (\(unreadCount))", isOn: $unreadOnly)
                .disabled(!unreadOnly && unreadCount == 0)
            Divider()
            Picker("Sidebar View", selection: Binding(get: { groupMode }, set: onSelectGroup)) {
                ForEach(PCodeSidebarGroupMode.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.menu)
            if groupMode == .todo {
                Picker("Move to Done After", selection: $doneAfterDays) {
                    ForEach(PCodeSessionDone.quietDayOptions, id: \.self) { days in
                        Text(PCodeSessionDone.title(quietDays: days)).tag(days)
                    }
                }
                .pickerStyle(.menu)
            }
            if groupMode == .project {
                Toggle("Hide Inactive Projects", isOn: $hideInactive)
                    .disabled(unreadOnly)
                Picker("Sort Within Projects", selection: Binding(get: { sortMode }, set: onSelectSort)) {
                    ForEach(PCodeSidebarSortMode.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.menu)
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovering ? Color.primary.opacity(0.9) : Color.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 24, height: 22)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(hovering ? PCodeSidebarStyle.hoverFill(colorScheme: colorScheme) : Color.clear)
        )
        .contentShape(Rectangle())
        .fixedSize()
        .onHover { hovering = $0 }
        .help(Self.help(groupMode: groupMode, sortMode: sortMode))
        .accessibilityLabel("Sidebar View")
        .accessibilityValue(Self.help(groupMode: groupMode, sortMode: sortMode))
    }

    static func help(groupMode: PCodeSidebarGroupMode, sortMode: PCodeSidebarSortMode) -> String {
        let group = "Sidebar View: \(groupMode.title)"
        return groupMode == .project ? "\(group), Sort Within Projects: \(sortMode.title)" : group
    }
}

/// The sidebar header's project filter: tick one or more projects to list only their sessions.
struct PCodeSidebarProjectFilterControl: View {
    let projects: [PCodeProjectGroup]
    let filter: Set<String>
    let onChange: (Set<String>) -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let title = Self.title(projects: projects, filter: filter)
        let help = title.map { "Filtered to \($0)" } ?? "Filter by project"
        Menu {
            Toggle("All Projects", isOn: Binding(get: { filter.isEmpty }, set: { _ in onChange([]) }))
            Divider()
            ForEach(Self.options(projects), id: \.path) { option in
                Toggle(option.title, isOn: Binding(
                    get: { filter.contains(option.path) },
                    set: { _ in onChange(filter.symmetricDifference([option.path])) }))
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(title != nil ? Color.accentColor : hovering ? Color.primary.opacity(0.9) : Color.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 24, height: 22)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(title != nil ? Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.10)
                    : hovering ? PCodeSidebarStyle.hoverFill(colorScheme: colorScheme) : Color.clear)
        )
        .contentShape(Rectangle())
        .fixedSize()
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel("Filter by project")
        .accessibilityValue(title ?? "All Projects")
    }

    /// What the list is limited to: the project's name, or how many. Nil when unfiltered.
    static func title(projects: [PCodeProjectGroup], filter: Set<String>) -> String? {
        let shown = projects.filter { filter.contains($0.path) }
        return shown.count > 1 ? "\(shown.count) projects" : shown.first?.name
    }

    /// Projects in sidebar order; ones sharing a name also show their path.
    static func options(_ projects: [PCodeProjectGroup]) -> [(path: String, title: String)] {
        let counts = Dictionary(projects.map { ($0.name, 1) }, uniquingKeysWith: +)
        return projects.map { project in
            let shared = counts[project.name, default: 0] > 1
            return (project.path, shared
                ? "\(project.name) (\((project.path as NSString).abbreviatingWithTildeInPath))" : project.name)
        }
    }
}

// MARK: - View menu item

/// Mirror the sidebar's project sort choices in View.
final class PCodeSidebarSortMenu: NSObject, NSMenuItemValidation {
    static let shared = PCodeSidebarSortMenu()
    /// Names its scope: it is disabled outside Projects, where it does nothing.
    static let title = "Sort Within Projects"

    /// Why the item is disabled, as a tooltip (nil while it is enabled).
    static func toolTip(for groupMode: PCodeSidebarGroupMode) -> String? {
        groupMode == .project
            ? nil
            : "Only applies to the Projects view. \(groupMode.title) sets its own order."
    }

    func install(in viewMenu: NSMenu) {
        guard viewMenu.item(withTitle: Self.title) == nil else { return }
        let options = NSMenu(title: Self.title)
        for mode in PCodeSidebarSortMode.allCases {
            let item = options.addItem(withTitle: mode.title, action: #selector(selectSort(_:)), keyEquivalent: "")
            item.representedObject = mode.rawValue
            item.target = self
        }
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: Self.title, action: nil, keyEquivalent: "").submenu = options
    }

    private var workspace: PCodeWorkspace? { PCodeWorkspaceController.existing?.workspace }

    @objc func selectSort(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = PCodeSidebarSortMode(rawValue: raw),
              let workspace, workspace.sidebarGroupMode == .project else { return }
        workspace.setSidebarSortMode(mode)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let workspace else {
            menuItem.state = .off
            return false
        }
        menuItem.state = (menuItem.representedObject as? String) == workspace.sidebarSortMode.rawValue ? .on : .off
        // Sort Within Projects applies only to project folders; Status and Recent set their own order.
        menuItem.toolTip = Self.toolTip(for: workspace.sidebarGroupMode)
        return workspace.sidebarGroupMode == .project
    }
}
