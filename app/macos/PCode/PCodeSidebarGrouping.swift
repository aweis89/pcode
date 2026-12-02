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

/// One visual item inside a folder's single `ForEach`. Keeping headers and rows in one
/// flat list lets SwiftUI smoothly slide a row between sections instead of cross-fading.
enum PCodeSidebarFolderItem: Identifiable {
    case header(section: PCodeSidebarSectionKind, count: Int, isFirst: Bool)
    case row(PCodeSidebarForkTree.Entry)

    var id: String {
        switch self {
        case .header(let section, _, _): return "section-\(section.rawValue)"
        case .row(let entry): return entry.id
        }
    }

    var rowEntry: PCodeSidebarForkTree.Entry? {
        if case .row(let entry) = self { return entry }
        return nil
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
