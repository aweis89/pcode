import AppKit
import SwiftUI

/// How the sidebar groups sessions: into project folders, status sections, or not at all.
///
/// Raw values predate the Sidebar View menu (`folders` was "Project Folders", `flat` was
/// "Flat List") and stay so saved preferences keep working.
enum PCodeSidebarGroupMode: String, CaseIterable, Equatable {
    /// Needs You, Running, Pinned, Unread, and Idle sections across all projects.
    case status = "flat"
    /// Project folder sections, each ordered by `PCodeSidebarSortMode`.
    case project = "folders"
    /// One list across all projects, most recent first.
    case none = "none"

    var title: String {
        switch self {
        case .project: return "Projects"
        case .status: return "Status"
        case .none: return "Recent"
        }
    }

    var shortHelp: String {
        switch self {
        case .project: return "Sessions grouped inside project folders"
        case .status: return "All sessions grouped into Needs You, Running, Pinned, Unread, and Idle"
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

/// Logical sections in status grouping (`PCodeSidebarGroupMode.status`).
enum PCodeSidebarFlatSectionKind: String, Equatable, Hashable, CaseIterable {
    case needsYou
    case running
    case pinned
    case unread
    case idle

    /// Keep folded pins closed on restore and passive status changes.
    func shouldRevealSelection(previousKey: String? = nil) -> Bool {
        self != .pinned || previousKey != nil
    }

    var title: String {
        switch self {
        case .needsYou: return "Needs You"
        case .running: return "Running"
        case .unread: return "Unread"
        case .pinned: return "Pinned"
        case .idle: return "Idle"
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
    /// Conveyor-belt grouping: Pinned -> Inbox -> Running -> Inactive (newest first).
    case byStatus = "status"
    /// Classic order: drafts, starred, open, hosted, recent.
    case classic = "classic"

    var title: String {
        switch self {
        case .byStatus: return "Status"
        case .classic: return "Recent"
        }
    }

    var shortHelp: String {
        switch self {
        case .byStatus: return "Pinned, then needs you, unread, running, and idle"
        case .classic: return "Open sessions, then most recent"
        }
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
    static func showsUnreadDot(activity: PCodeSessionPane.Activity?, unread: Bool) -> Bool {
        unread && (activity == nil || activity == .idle)
    }

    /// Width of the trailing hover controls before they have been measured: the fixed
    /// buttons only (Mark as Read, Pin, Archive, …). A fork pill or browser globe is
    /// picked up by the measurement a frame later.
    static func estimatedHoverControlsWidth(
        compact: Bool, showsMarkRead: Bool, showsPin: Bool, showsArchive: Bool
    ) -> CGFloat {
        let button: CGFloat = compact ? 15 : 16
        let menu: CGFloat = compact ? 14 : 15
        let spacing: CGFloat = compact ? 2 : 3
        let buttons = [showsMarkRead, showsPin, showsArchive].filter { $0 }.count
        return menu + CGFloat(buttons) * (button + spacing)
    }

    /// SF Symbol for the unread row's quick Mark as Read hover button.
    static let markReadSymbol = "envelope.open"

    /// Whether a hovered row shows the quick Mark as Read button beside Pin/Archive.
    static func showsMarkReadButton(unread: Bool, hasAction: Bool) -> Bool {
        unread && hasAction
    }
}

/// Keep selected requests and failures in Needs You while they are being resolved.
struct PCodeSidebarStickyRow: Equatable {
    var key: String
    /// Preserves the row's sub-priority inside `Inbox` if it was waiting when selected.
    let wasWaiting: Bool
    /// Preserves the row's queue arrival timestamp while sticky.
    let arrivedAt: Date?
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
        let workStatus: PCodeWorkSnapshot.Status?
        let isUnread: Bool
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
        let unreadOpenedAt: Date?

        init(
            id: ID,
            key: String,
            sessionID: String? = nil,
            forkedFrom: String? = nil,
            isDraft: Bool,
            isStarred: Bool,
            activity: PCodeSessionPane.Activity,
            workStatus: PCodeWorkSnapshot.Status? = nil,
            isUnread: Bool,
            waitingSince: Date?,
            finishedAt: Date?,
            runningSince: Date?,
            recencyDate: Date?,
            createdDate: Date? = nil,
            unreadOpenedAt: Date? = nil
        ) {
            self.id = id
            self.key = key
            self.sessionID = sessionID
            self.forkedFrom = forkedFrom
            self.isDraft = isDraft
            self.isStarred = isStarred
            self.activity = activity
            self.workStatus = workStatus
            self.isUnread = isUnread
            self.waitingSince = waitingSince
            self.finishedAt = finishedAt
            self.runningSince = runningSince
            self.recencyDate = recencyDate
            self.createdDate = createdDate
            self.unreadOpenedAt = unreadOpenedAt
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

    /// Ordinary unread rows must move as soon as they are read.
    static func sticky(
        forSelectedKey key: String?,
        isDraft: Bool,
        activity: PCodeSessionPane.Activity,
        waitingSince: Date?,
        finishedAt: Date?
    ) -> PCodeSidebarStickyRow? {
        guard let key, !key.isEmpty, !isDraft else { return nil }
        if activity == .waiting {
            return PCodeSidebarStickyRow(key: key, wasWaiting: true, arrivedAt: waitingSince ?? finishedAt)
        }
        guard activity == .failed else { return nil }
        return PCodeSidebarStickyRow(key: key, wasWaiting: false, arrivedAt: finishedAt)
    }

    /// Shared by Status and project folders. Missing dates sort last; ties keep input order.
    private struct Attention: Comparable {
        enum Reason: Int { case waiting, failed, review, unread }
        let reason: Reason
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

    private static func attention<ID: Hashable>(
        for candidate: Candidate<ID>, offset: Int, sticky: PCodeSidebarStickyRow?
    ) -> Attention? {
        guard !candidate.isDraft, candidate.activity != .running else { return nil }
        let pin = sticky?.key == candidate.key ? sticky : nil
        if candidate.activity == .waiting {
            let date = candidate.waitingSince ?? candidate.runningSince ?? candidate.finishedAt ?? candidate.recencyDate
            return Attention(reason: .waiting, date: date, offset: offset)
        }
        let date = pin?.arrivedAt ?? candidate.finishedAt ?? candidate.recencyDate
        if pin?.wasWaiting == true { return Attention(reason: .waiting, date: date, offset: offset) }
        if candidate.activity == .failed || pin != nil {
            return Attention(reason: .failed, date: date, offset: offset)
        }
        if candidate.workStatus?.needsAction == true {
            return Attention(reason: .review, date: date, offset: offset)
        }
        guard candidate.isUnread else { return nil }
        return Attention(reason: .unread, date: date, offset: offset)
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
    /// 3. `needsYou`: families with any waiting/failed/unread/sticky member (waiting and failures FIFO, unread newest first)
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
            // Project folders mix unread and actionable items in one lane. Leave
            // shipped work and running checks out of it without clearing unread.
            if let priority = attention(for: candidate, offset: offset, sticky: sticky),
               priority.reason != .unread || (candidate.workStatus != .done && candidate.workStatus?.pendingVerification != true) {
                return ClassifiedCandidate(
                    offset: offset, section: .needsYou, attention: priority,
                    runningDate: nil, isStarred: candidate.isStarred,
                    recencyDate: candidate.recencyDate, memberTier: priority.reason == .waiting ? 0 : 1
                )
            }
            if candidate.activity == .running {
                return ClassifiedCandidate(
                    offset: offset, section: .running, attention: nil,
                    runningDate: candidate.runningSince ?? candidate.recencyDate,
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
                        activeIDs.insert(id)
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
    /// 3. `needsYou`: waiting and failures FIFO, unread newest first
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
            if let priority = attention(for: candidate, offset: offset, sticky: sticky),
               priority.reason != .unread || !candidate.isStarred {
                attentionEntries.append((priority, candidate.id))
                continue
            }
            if candidate.activity == .running {
                runningEntries.append((offset, candidate.runningSince ?? candidate.recencyDate, candidate.id))
                continue
            }
            var date = candidate.recencyDate ?? candidate.finishedAt
            if !candidate.isStarred, let opened = candidate.unreadOpenedAt {
                date = max(date ?? opened, opened)
            }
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
            if groupMode == .project {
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

// MARK: - View menu item

/// Adds "Sort Within Projects by Status" to the View menu so the project folders' Sort Within
/// Projects is also discoverable and toggleable from the menu bar.
final class PCodeSidebarSortMenu: NSObject, NSMenuItemValidation {
    static let shared = PCodeSidebarSortMenu()
    /// Names its scope: it is disabled outside Projects, where it does nothing.
    static let title = "Sort Within Projects by Status"

    /// Why the item is disabled, as a tooltip (nil while it is enabled).
    static func toolTip(for groupMode: PCodeSidebarGroupMode) -> String? {
        groupMode == .project
            ? nil
            : "Only applies to the Projects view. \(groupMode.title) sets its own order."
    }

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
        // Sort Within Projects applies only to project folders; Status and Recent set their own order.
        menuItem.toolTip = Self.toolTip(for: workspace.sidebarGroupMode)
        return workspace.sidebarGroupMode == .project
    }
}
