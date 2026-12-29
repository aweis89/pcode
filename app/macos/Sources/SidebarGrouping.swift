import AppKit
import SwiftUI

/// How the sidebar groups sessions: into project folders, status sections, or not at all.
///
/// Raw values predate the Sidebar View menu (`folders` was "Project Folders", `flat` was
/// "Flat List") and stay so saved preferences keep working.
enum SidebarGroupMode: String, CaseIterable, Equatable {
    /// Pinned, what needs the user, drafts and unread, above Running and a folded Read section.
    case status = "flat"
    /// What is left to do, above a folded Done section (`SessionDone`).
    case todo = "todo"
    /// Project folder sections, each ordered by `SidebarSortMode`.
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
        case .status: return "What needs you, is running or is unread, with sessions you've read folded into Read"
        case .todo: return "Sessions to work through, with finished ones folded into Done"
        case .none: return "All sessions in one list, most recent first"
        }
    }
}

/// Brings the selected row into view when the list is rebuilt in another grouping.
///
/// Folder rows carry per-transition render ids (`SidebarTransitionPlanner`), so
/// rather than scroll to a row's `ForEach` id, the selected row alone marks itself
/// with `selectedRowID` on a background, leaving every row's identity alone.
enum SidebarScrollTarget {
    static let selectedRowID = "PCodeSidebarSelectedRow"

    /// Whether a group-mode change should scroll: the unread filter keeps its own list
    /// across groupings, and with nothing selected there is nothing to reveal.
    static func shouldReveal(unreadFilterOn: Bool, hasSelection: Bool) -> Bool {
        !unreadFilterOn && hasSelection
    }
}

/// Logical sections in the Status view, and the To Do view, which shares Pinned and Running.
enum SidebarFlatSectionKind: String, Equatable, Hashable, CaseIterable {
    case pinned
    case needsYou
    /// New sessions with nothing sent yet. Apart from Read, whose tray is folded by default.
    case drafts
    case unread
    case running
    /// Nothing new in it and nothing running. A new reply takes a session back out.
    case read
    case todo
    case done

    /// Whether this section ends in the saved sessions the sidebar loads a page at a time.
    var pagesHistory: Bool { self == .read || self == .done }

    var title: String {
        switch self {
        case .needsYou: return "Needs You"
        case .running: return "Running"
        case .unread: return "Unread"
        case .pinned: return "Pinned"
        case .drafts: return "Drafts"
        case .read: return "Read"
        case .todo: return "To Do"
        case .done: return "Done"
        }
    }
}

/// Shared visual tokens for calmer sidebar styling in both flat and folder modes.
enum SidebarStyle {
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
enum SidebarSortMode: String, CaseIterable, Equatable {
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
struct ProjectSessionOrder {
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

    private func key(id: String, saved: SessionInfo?) -> Key {
        // Legacy sessions without creation metadata sort last, never by last update or attach time.
        Key(date: draftDates[id] ?? saved?.createdDate ?? .distantPast, id: id)
    }

    func indices(
        _ rows: [SidebarRow], history: [String: SessionInfo], stable: Bool,
        recentActivity: (SidebarRow) -> Date?
    ) -> [Int] {
        let keys = rows.map { row in
            stable ? key(for: row, history: history)
                : Key(date: recentActivity(row) ?? .distantPast, id: row.key)
        }
        return rows.indices.sorted { keys[$0] < keys[$1] }
    }

    private func key(for row: SidebarRow, history: [String: SessionInfo]) -> Key {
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
    func nextLimit(in path: String, history: [String: SessionInfo], visible: Set<String>,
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
        history: [String: SessionInfo], keep: Set<String>, pinned: Set<String>,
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

/// Logical sections inside a project folder when `SidebarSortMode.byStatus` is active.
enum SidebarSectionKind: String, Equatable, Hashable, CaseIterable {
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
final class MenuTracking {
    static let shared = MenuTracking()
    private var depth = 0
    private var waiters: [() -> Void] = []

    private init() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MenuTracking.shared.depth += 1 }
        }
        center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let tracking = MenuTracking.shared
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
enum SidebarRowLayout {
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
        activity: SessionPane.Activity?, unread: Bool, runningCommands: Int = 0
    ) -> Bool {
        unread && runningCommands == 0 && (activity == nil || activity == .idle)
    }

    /// A pinned row's pin takes the status slot whenever no activity needs it, so pins stand
    /// out without a heading and leave the title its room. Otherwise it joins the metadata.
    static func pinLeads(
        isPinned: Bool, activity: SessionPane.Activity?, runningCommands: Int = 0
    ) -> Bool {
        isPinned && runningCommands == 0 && (activity == nil || activity == .idle)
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

    /// The second line of a two-line row: project, age, and To Do's Done button.
    static let metadataLineHeight: CGFloat = 16
    static let doneButtonWidth: CGFloat = 20
    /// How far the Done button's frame reaches into the row's trailing padding.
    static let doneButtonOutset: CGFloat = 3
    static let metadataButtonSpacing: CGFloat = 4
    static let reviewButtonWidth: CGFloat = 15

    /// Room the second line leaves at its end for the Done and review buttons.
    static func metadataButtonsWidth(showsDone: Bool, showsReview: Bool) -> CGFloat {
        (showsDone ? doneButtonWidth - doneButtonOutset + metadataButtonSpacing : 0)
            + (showsReview ? reviewButtonWidth + metadataButtonSpacing : 0)
    }

    /// SF Symbol for the unread row's quick Mark as Read hover button.
    static let markReadSymbol = "envelope.open"

    /// Whether a hovered row shows the quick Mark as Read button beside Pin/Archive.
    static func showsMarkReadButton(unread: Bool, hasAction: Bool) -> Bool {
        unread && hasAction
    }
}

/// A queue position, not a copy of the row's live status or unread flag.
struct SidebarStickyRow: Equatable {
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
enum SidebarGrouping {
    struct Candidate<ID: Hashable> {
        let id: ID
        let key: String
        let sessionID: String?
        let forkedFrom: String?
        let isDraft: Bool
        let isStarred: Bool
        let activity: SessionPane.Activity
        /// Commands still running; they keep an idle row in `Running`.
        let runningCommands: Int
        let workStatus: WorkSnapshot.Status?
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
            activity: SessionPane.Activity,
            runningCommands: Int = 0,
            workStatus: WorkSnapshot.Status? = nil,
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
        let kind: SidebarSectionKind
        let ids: [ID]
    }

    /// Family-grouped status section where forked parents and descendants always travel together
    /// to their highest-priority section while preserving member tiers.
    struct FamilySection<ID: Hashable>: Equatable {
        let kind: SidebarSectionKind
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
        activity: SessionPane.Activity,
        runningCommands: Int = 0,
        waitingSince: Date?,
        finishedAt: Date?,
        runningSince: Date? = nil,
        recencyDate: Date? = nil,
        workStatus: WorkSnapshot.Status? = nil,
        isUnread: Bool = false,
        inProject: Bool = false
    ) -> SidebarStickyRow? {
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
        let reason: SidebarStickyRow.Reason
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
        for candidate: Candidate<ID>, offset: Int, sticky: SidebarStickyRow?, inProject: Bool
    ) -> Attention? {
        let live = Self.sticky(
            forSelectedKey: candidate.key, isDraft: candidate.isDraft, activity: candidate.activity,
            runningCommands: candidate.runningCommands,
            waitingSince: candidate.waitingSince, finishedAt: candidate.finishedAt,
            runningSince: candidate.runningSince, recencyDate: candidate.recencyDate,
            workStatus: candidate.workStatus, isUnread: candidate.isUnread, inProject: inProject
        )
        var position = sticky?.key == candidate.key ? sticky?.promoting(to: live) : live
        // Status keeps the open session's place only while it had asked for something. A reply
        // goes to Read once read, open or not, so that is where to find it after leaving.
        if !inProject, let reason = position?.reason, reason == .unread || reason == .running { position = live }
        return position.map { Attention(reason: $0.reason, date: $0.arrivedAt, offset: offset) }
    }

    private struct ClassifiedCandidate {
        let offset: Int
        let section: SidebarSectionKind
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
        sticky: SidebarStickyRow? = nil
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

        func makeSection(kind: SidebarSectionKind, groups: [[Int]]) -> FamilySection<ID> {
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
        sticky: SidebarStickyRow? = nil
    ) -> [Section<ID>] {
        familySections(candidates, sticky: sticky).map { Section(kind: $0.kind, ids: $0.ids) }
    }

    struct FlatSection<ID: Hashable>: Equatable {
        let kind: SidebarFlatSectionKind
        let ids: [ID]
        var countAdjustment = 0
        var liveCount: Int { ids.count + countAdjustment }
    }

    /// What the user can act on comes first. Running sits below it, so runs starting and ending
    /// don't move those rows. Active status takes precedence over pins. Pinned and Read each sort by recency.
    static func flatSections<ID: Hashable>(
        _ candidates: [Candidate<ID>],
        sticky: SidebarStickyRow? = nil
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
        let pinned = idleEntries.filter(\.isStarred).map(\.id)
        let drafts = idleEntries.filter(\.isDraft).map(\.id)
        if !pinned.isEmpty {
            result.append(FlatSection(kind: .pinned, ids: pinned))
        }
        if !needsYou.isEmpty {
            result.append(FlatSection(kind: .needsYou, ids: needsYou.map(\.id)))
        }
        let read = idleEntries.filter { !$0.isStarred && !$0.isDraft }.map(\.id)
        if !drafts.isEmpty {
            result.append(FlatSection(kind: .drafts, ids: drafts))
        }
        if !unread.isEmpty {
            result.append(FlatSection(kind: .unread, ids: unread.map(\.id)))
        }
        if !runningEntries.isEmpty {
            result.append(FlatSection(kind: .running, ids: runningEntries.map(\.id)))
        }
        if !read.isEmpty {
            result.append(FlatSection(kind: .read, ids: read))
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
    static func todoSections<ID: Hashable>(_ candidates: [Candidate<ID>]) -> [FlatSection<ID>] {
        let open = candidates.filter { $0.doneDate == nil }.map { candidate in
            var candidate = candidate
            candidate.isUnread = false
            return candidate
        }
        let queues = flatSections(open)
        let todo = queues.filter { [.needsYou, .drafts, .read].contains($0.kind) }
        var done: [(offset: Int, date: Date, id: ID)] = []
        for (offset, candidate) in candidates.enumerated() {
            if let date = candidate.doneDate { done.append((offset, date, candidate.id)) }
        }
        done.sort { $0.date == $1.date ? $0.offset < $1.offset : $0.date > $1.date }

        var result = queues.filter { $0.kind == .pinned }
        result.append(FlatSection(kind: .todo, ids: todo.flatMap(\.ids)))
        result += queues.filter { $0.kind == .running }
        if !done.isEmpty { result.append(FlatSection(kind: .done, ids: done.map(\.id))) }
        return result
    }

}

/// Tracks when each sidebar row entered `.running` or `.waiting` so the conveyor-belt
/// sections keep stable start order even as detached host heartbeats bump `updated`.
struct SidebarActivityTracker: Equatable {
    private(set) var runningSince: [String: Date] = [:]
    private(set) var waitingSince: [String: Date] = [:]

    mutating func sync(
        activities: [(key: String, activity: SessionPane.Activity, fallbackDate: Date?)],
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

    mutating func record(key: String, activity: SessionPane.Activity, at date: Date = Date()) {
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
enum SidebarFolderItem: Identifiable {
    case row(SidebarForkTree.Entry, section: SidebarSectionKind? = nil)
    case quietForksToggle(SidebarForkTree.QuietToggle, section: SidebarSectionKind)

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

    var rowEntry: SidebarForkTree.Entry? {
        if case .row(let entry, _) = self { return entry }
        return nil
    }
}

/// Direction a relocating sidebar row is arriving from, used to give its entrance a subtle
/// directional settle without dragging its text through intermediate rows.
enum SidebarArrivalDirection: Equatable {
    case neutral
    case fromAbove
    case fromBelow
}

/// Minimal row identity and section snapshot fed into `SidebarTransitionPlanner`.
struct SidebarRowIdentitySnapshot: Equatable {
    let rowID: String
    let section: SidebarSectionKind?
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
struct SidebarTransitionPlanner {
    struct ResolvedRow: Equatable {
        let renderID: String
        let arrivalDirection: SidebarArrivalDirection
    }

    private(set) var lastRows: [SidebarRowIdentitySnapshot]?
    private(set) var lastReduceMotion = false
    private(set) var generations: [String: Int] = [:]
    private(set) var arrivalDirections: [String: SidebarArrivalDirection] = [:]
    /// Keeps the original render key for a pane across `p:<uuid>` -> `s:<id>` rebinding so
    /// SwiftUI does not tear down the row when a blank draft sends its first prompt.
    private var stableRenderKeys: [String: String] = [:]
    private var cachedResolved: [String: ResolvedRow] = [:]

    /// Resolve stable or bumped render IDs for `rows`. Cached and idempotent when `rows` and
    /// `reduceMotion` match the previous call so repeated SwiftUI `body` passes do no work.
    mutating func resolve(
        _ rows: [SidebarRowIdentitySnapshot],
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
        _ rows: [SidebarRowIdentitySnapshot]
    ) -> [SidebarRowIdentitySnapshot] {
        var seen: Set<String> = []
        seen.reserveCapacity(rows.count)
        return rows.filter { seen.insert($0.rowID).inserted }
    }

    private mutating func applyTransition(
        from prev: [SidebarRowIdentitySnapshot],
        to next: [SidebarRowIdentitySnapshot],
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

        let canonicalPrev: [SidebarRowIdentitySnapshot] = prev.map { row in
            guard let newID = reboundOldToNew[row.rowID] else { return row }
            return SidebarRowIdentitySnapshot(rowID: newID, section: row.section, paneID: row.paneID)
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
        var prevSectionByID: [String: SidebarSectionKind?] = [:]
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
        var sectionPrevCounts: [SidebarSectionKind?: Int] = [:]
        for row in prevSurviving where nextSectionByID[row.rowID] == row.section {
            let local = sectionPrevCounts[row.section, default: 0]
            sectionPrevLocalIdx[row.rowID] = local
            sectionPrevCounts[row.section] = local + 1
        }
        var sectionNextLocalIdx: [String: Int] = [:]
        var sectionNextCounts: [SidebarSectionKind?: Int] = [:]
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
final class SidebarFolderTransitionState: ObservableObject {
    struct RenderItem: Identifiable {
        let id: String
        let item: SidebarFolderItem
        let arrivalDirection: SidebarArrivalDirection
    }

    private var planner = SidebarTransitionPlanner()

    func resolve(
        _ items: [SidebarFolderItem],
        reduceMotion: Bool = false
    ) -> [RenderItem] {
        var seenKeys: Set<String> = []
        seenKeys.reserveCapacity(items.count)
        var stableKeyByItemIndex: [Int: String] = [:]
        var snapshots: [SidebarRowIdentitySnapshot] = []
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
                snapshots.append(SidebarRowIdentitySnapshot(rowID: key, section: section, paneID: paneID))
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
                snapshots.append(SidebarRowIdentitySnapshot(rowID: key, section: section, paneID: nil))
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
private struct SidebarTransactionTransition: Transition {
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
enum SidebarMotion {
    /// Crisp, critically-damped spring: immediate launch with smooth landing and zero bounce.
    static var reorder: Animation {
        .snappy(duration: Motion.scaled(Motion.listReorderDuration), extraBounce: 0)
    }

    /// A started backlog task gliding up into its new session row; a touch slower than a
    /// reorder since it usually travels across the whole folder.
    static var taskLaunchAnimation: Animation {
        .smooth(duration: Motion.scaled(0.38), extraBounce: 0)
    }

    /// Relocating rows tuck cleanly out of their old section before surviving rows reach the
    /// vacated space, then settle gently into their destination slot in sync with the spring.
    static func rowTransition(
        section: SidebarSectionKind?,
        arrivalDirection: SidebarArrivalDirection,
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
            enterAnimation = .easeOut(duration: Motion.scaled(0.125)).delay(Motion.scaled(0.03))
        case .fromBelow:
            enterOffsetY = 5
            enterScale = 0.985
            enterAnimation = .easeOut(duration: Motion.scaled(0.125)).delay(Motion.scaled(0.03))
        case .neutral:
            enterOffsetY = 0
            enterScale = 1
            enterAnimation = nil
        }
        return AnyTransition(SidebarTransactionTransition(
            enterOffsetY: enterOffsetY,
            exitOffsetY: exitOffsetY,
            enterScale: enterScale,
            exitScale: 0.985,
            enterAnimation: enterAnimation,
            exitAnimation: .easeOut(duration: Motion.scaled(0.065))
        ))
    }
}

// MARK: - Sidebar UI pieces

/// The size every icon control at the top of the sidebar shares.
enum SidebarHeaderIcon {
    static let width: CGFloat = 24
    static let height: CGFloat = 24
    static let font = Font.system(size: 12.5, weight: .medium)
}

/// Geometry for the labelled action row at the top of the sidebar (New Conversation).
enum SidebarActionRow {
    static let height: CGFloat = 28
    static let horizontalPadding: CGFloat = 8
    static let cornerRadius: CGFloat = 7
    static let iconWidth: CGFloat = 16
    static let iconFont = Font.system(size: 12, weight: .medium)
    static let labelFont = Font.system(size: 12.5, weight: .medium)
}

/// The sidebar action row's shape and fills. It rests unfilled: in the sidebar a resting
/// fill means "you are here"; hover and press add a transient one.
struct SidebarActionRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    private struct Row: View {
        let configuration: Configuration
        @State private var hovering = false
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: SidebarActionRow.cornerRadius, style: .continuous)
            configuration.label
                .padding(.horizontal, SidebarActionRow.horizontalPadding)
                .frame(maxWidth: .infinity)
                .frame(height: SidebarActionRow.height)
                .background(fill, in: shape)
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

/// The sidebar's ⋯ menu: how the session list is laid out, and adding a project to it.
/// Sort Within Projects shows only for Projects (the other views set their own order).
struct SidebarOptionsControl: View {
    let groupMode: SidebarGroupMode
    let sortMode: SidebarSortMode
    let unreadOnly: Bool
    @Binding var hideInactive: Bool
    let onSelectGroup: (SidebarGroupMode) -> Void
    let onSelectSort: (SidebarSortMode) -> Void
    /// Nil when there is nothing to mark.
    let onMarkAllDone: (() -> Void)?
    let onAddProject: () -> Void

    var body: some View {
        Menu {
            Picker("Sidebar View", selection: Binding(get: { groupMode }, set: onSelectGroup)) {
                ForEach(SidebarGroupMode.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.inline)
            if groupMode == .project {
                Divider()
                Toggle("Hide Inactive Projects", isOn: $hideInactive)
                    .disabled(unreadOnly)
                Picker("Sort Within Projects", selection: Binding(get: { sortMode }, set: onSelectSort)) {
                    ForEach(SidebarSortMode.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.menu)
            }
            if groupMode == .todo {
                Divider()
                Button("Mark All Done…") { onMarkAllDone?() }
                    .disabled(onMarkAllDone == nil)
            }
            Divider()
            Button("Open or Add Project…", action: onAddProject)
            // The title bar's own button makes way in a narrow sidebar.
            Button("Extensions…") { SettingsController.shared.show(tab: SettingsPane.extensions.rawValue) }
        } label: {
            Image(systemName: "ellipsis")
                .font(SidebarHeaderIcon.font)
                .foregroundStyle(Color.secondary)
                .sidebarHeaderIconFrame()
        }
        .sidebarHeaderMenu(active: false)
        .help(Self.help(groupMode: groupMode, sortMode: sortMode))
        .accessibilityLabel("Sidebar Options")
        .accessibilityValue(Self.help(groupMode: groupMode, sortMode: sortMode))
    }

    static func help(groupMode: SidebarGroupMode, sortMode: SidebarSortMode) -> String {
        let group = "Sidebar View: \(groupMode.title)"
        return groupMode == .project ? "\(group), Sort Within Projects: \(sortMode.title)" : group
    }
}

/// The sidebar's filter: tick one or more projects to list only their sessions, and
/// Unread Only on top of that. The icon turns into the project's initials (or how many
/// projects) while projects are ticked, and gets a dot while Unread Only is on.
struct SidebarFilterControl: View {
    let projects: [ProjectGroup]
    let filter: Set<String>
    @Binding var unreadOnly: Bool
    let unreadCount: Int
    let onChange: (Set<String>) -> Void

    var body: some View {
        let badge = Self.badge(projects: projects, filter: filter)
        let active = badge != nil || unreadOnly
        let summary = Self.summary(projects: projects, filter: filter, unreadOnly: unreadOnly)
        Menu {
            Toggle("All Projects", isOn: Binding(get: { filter.isEmpty }, set: { _ in onChange([]) }))
            Divider()
            ForEach(Self.options(projects), id: \.path) { option in
                Toggle(option.title, isOn: Binding(
                    get: { filter.contains(option.path) },
                    set: { _ in onChange(filter.symmetricDifference([option.path])) }))
            }
            Divider()
            Toggle("Unread Only (\(unreadCount))", isOn: $unreadOnly)
                .disabled(!unreadOnly && unreadCount == 0)
            if active {
                Divider()
                Button("Clear Filters") {
                    unreadOnly = false
                    onChange([])
                }
            }
        } label: {
            Group {
                if let badge {
                    Text(badge).font(.system(size: 10, weight: .bold))
                } else {
                    Image(systemName: "line.3.horizontal.decrease").font(SidebarHeaderIcon.font)
                }
            }
            .foregroundStyle(active ? Color.accentColor : Color.secondary)
            .sidebarHeaderIconFrame()
        }
        .sidebarHeaderMenu(active: active)
        .overlay(alignment: .topTrailing) {
            if unreadOnly {
                Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                    .offset(x: 1, y: -1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .help(active ? "Filtered to \(summary)" : "Filter by project or unread")
        .accessibilityLabel("Filter Sessions")
        .accessibilityValue(summary)
    }

    /// What the list is limited to: the project's name, or how many. Nil when unfiltered.
    static func title(projects: [ProjectGroup], filter: Set<String>) -> String? {
        let shown = projects.filter { filter.contains($0.path) }
        return shown.count > 1 ? "\(shown.count) projects" : shown.first?.name
    }

    /// The whole filter in words, for the tooltip and VoiceOver.
    static func summary(projects: [ProjectGroup], filter: Set<String>, unreadOnly: Bool) -> String {
        let title = title(projects: projects, filter: filter)
        guard unreadOnly else { return title ?? "All Projects" }
        return title.map { "\($0), unread only" } ?? "unread only"
    }

    /// What stands in for the icon while projects are ticked. Nil when unfiltered.
    static func badge(projects: [ProjectGroup], filter: Set<String>) -> String? {
        let shown = projects.filter { filter.contains($0.path) }
        return shown.count > 1 ? "\(shown.count)" : shown.first.map { initials($0.name) }
    }

    /// The first letters of a name's first two words, or of its only word.
    static func initials(_ name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
        guard let first = words.first else { return String(name.prefix(2)) }
        return (words.count > 1 ? "\(first.prefix(1))\(words[1].prefix(1))" : String(first.prefix(2))).uppercased()
    }

    /// Projects in sidebar order; ones sharing a name also show their path.
    static func options(_ projects: [ProjectGroup]) -> [(path: String, title: String)] {
        let counts = Dictionary(projects.map { ($0.name, 1) }, uniquingKeysWith: +)
        return projects.map { project in
            let shared = counts[project.name, default: 0] > 1
            return (project.path, shared
                ? "\(project.name) (\((project.path as NSString).abbreviatingWithTildeInPath))" : project.name)
        }
    }
}

/// One readable chip in the active-filters bar below the sidebar header.
struct SidebarActiveFilterPill: Identifiable, Equatable {
    enum Kind: Hashable {
        case project(String)
        case unreadOnly
        case hideInactive
    }

    let kind: Kind
    let label: String
    let symbol: String?
    let accessibilityRemoveLabel: String

    var id: Kind { kind }

    /// Builds readable active filter pills in sidebar order. Empty when no filters are active.
    static func pills(
        projects: [ProjectGroup],
        filter: Set<String>,
        unreadOnly: Bool,
        hideInactive: Bool = false,
        groupMode: SidebarGroupMode = .status
    ) -> [SidebarActiveFilterPill] {
        var result: [SidebarActiveFilterPill] = []
        if !filter.isEmpty {
            for option in SidebarFilterControl.options(projects) where filter.contains(option.path) {
                result.append(SidebarActiveFilterPill(
                    kind: .project(option.path),
                    label: option.title,
                    symbol: "folder",
                    accessibilityRemoveLabel: "Remove \(option.title) filter"
                ))
            }
        }
        if unreadOnly {
            result.append(SidebarActiveFilterPill(
                kind: .unreadOnly,
                label: "Unread Only",
                symbol: "circle.fill",
                accessibilityRemoveLabel: "Remove Unread Only filter"
            ))
        }
        if groupMode == .project, !unreadOnly, hideInactive {
            result.append(SidebarActiveFilterPill(
                kind: .hideInactive,
                label: "Active Projects",
                symbol: "eye.slash",
                accessibilityRemoveLabel: "Show inactive projects"
            ))
        }
        return result
    }
}

/// Compact strip below the sidebar header showing readable active filter pills and a one-click Clear button.
struct SidebarActiveFilterBar: View {
    @ObservedObject var list: SidebarStore

    private var hasAnyFilter: Bool {
        !list.projectFilter.isEmpty
            || list.unreadFilterOn
            || (list.groupMode == .project && !list.unreadFilterOn && list.hideInactiveProjects)
    }

    var body: some View {
        if hasAnyFilter {
            let pills = SidebarActiveFilterPill.pills(
                projects: list.projectFilter.isEmpty ? [] : list.projectGroups,
                filter: list.activeProjectFilter,
                unreadOnly: list.unreadFilterOn,
                hideInactive: list.hideInactiveProjects,
                groupMode: list.groupMode
            )
            if !pills.isEmpty {
                HStack(spacing: 6) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(pills) { pill in
                                pillButton(pill)
                            }
                        }
                        .padding(.vertical, 1)
                    }
                    Button("Clear") {
                        list.clearActiveFilters()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .fixedSize()
                    .help("Clear all active sidebar filters")
                    .accessibilityLabel("Clear Filters")
                }
                .padding(.horizontal, 10)
                .padding(.top, 2)
                .padding(.bottom, 5)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Active Filters")
            }
        }
    }

    private func pillButton(_ pill: SidebarActiveFilterPill) -> some View {
        Button {
            remove(pill.kind)
        } label: {
            HStack(spacing: 4) {
                if let symbol = pill.symbol {
                    Image(systemName: symbol)
                        .font(.system(size: pill.kind == .unreadOnly ? 6 : 9, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                Text(pill.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.9))
                    .lineLimit(1)
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.accentColor.opacity(0.12))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 0.75)
            )
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .help(pill.accessibilityRemoveLabel)
        .accessibilityLabel(pill.accessibilityRemoveLabel)
    }

    private func remove(_ kind: SidebarActiveFilterPill.Kind) {
        switch kind {
        case .project(let path):
            list.setProjectFilter(list.activeProjectFilter.subtracting([path]))
        case .unreadOnly:
            list.unreadFilterOn = false
        case .hideInactive:
            list.hideInactiveProjects = false
        }
    }
}

extension View {
    /// Make a menu look and hover like the icon buttons beside it. The borderless menu
    /// style would ignore the label's colour.
    fileprivate func sidebarHeaderMenu(active: Bool) -> some View {
        menuStyle(.button)
            .buttonStyle(ChromeToggleStyle(active: active))
            .menuIndicator(.hidden)
            .fixedSize()
    }

    func sidebarHeaderIconFrame() -> some View {
        frame(width: SidebarHeaderIcon.width, height: SidebarHeaderIcon.height)
            .contentShape(Rectangle())
    }
}

// MARK: - View menu item

/// Mirror the sidebar's project sort choices in View.
final class SidebarSortMenu: NSObject, NSMenuItemValidation {
    static let shared = SidebarSortMenu()
    /// Names its scope: it is disabled outside Projects, where it does nothing.
    static let title = "Sort Within Projects"

    /// Why the item is disabled, as a tooltip (nil while it is enabled).
    static func toolTip(for groupMode: SidebarGroupMode) -> String? {
        groupMode == .project
            ? nil
            : "Only applies to the Projects view. \(groupMode.title) sets its own order."
    }

    func install(in viewMenu: NSMenu) {
        guard viewMenu.item(withTitle: Self.title) == nil else { return }
        let options = NSMenu(title: Self.title)
        for mode in SidebarSortMode.allCases {
            let item = options.addItem(withTitle: mode.title, action: #selector(selectSort(_:)), keyEquivalent: "")
            item.representedObject = mode.rawValue
            item.target = self
        }
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: Self.title, action: nil, keyEquivalent: "").submenu = options
    }

    private var workspace: Workspace? { WorkspaceController.existing?.workspace }

    @objc func selectSort(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = SidebarSortMode(rawValue: raw),
              let workspace, workspace.sidebarList.groupMode == .project else { return }
        workspace.sidebarList.setSortMode(mode)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let workspace else {
            menuItem.state = .off
            return false
        }
        menuItem.state = (menuItem.representedObject as? String) == workspace.sidebarList.sortMode.rawValue ? .on : .off
        // Sort Within Projects applies only to project folders; Status and Recent set their own order.
        menuItem.toolTip = Self.toolTip(for: workspace.sidebarList.groupMode)
        return workspace.sidebarList.groupMode == .project
    }
}
