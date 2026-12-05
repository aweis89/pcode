import AppKit
import SwiftUI

/// One session row the sidebar can draw, of any kind.
///
/// A folder lists these in the order it draws them (`PCodeProjectGroup.visualRows`),
/// so the unread filter and Next/Previous Unread walk exactly what is on screen.
enum PCodeSidebarRow: Identifiable {
    case pane(PCodeSessionPane)
    case dormant(PCodeSessionInfo)
    case hosted(PCodeHostedSession)
    case recent(PCodeSessionInfo)

    init(_ row: PCodeOpenRow) {
        switch row {
        case .pane(let pane): self = .pane(pane)
        case .dormant(let info): self = .dormant(info)
        }
    }

    /// SwiftUI identity: differs per kind, so a session waking redraws its row.
    var id: String {
        switch self {
        case .pane(let pane): return "pane-\(pane.id.uuidString)"
        case .dormant(let info): return "dormant-\(info.id)"
        case .hosted(let hosted): return "hosted-\(hosted.id)"
        case .recent(let info): return "recent-\(info.id)"
        }
    }

    var sessionID: String? {
        switch self {
        case .pane(let pane): return pane.sessionID
        case .dormant(let info), .recent(let info): return info.id
        case .hosted(let hosted): return hosted.id
        }
    }

    /// The backlog task an open pane is gliding in from (`PCodeSessionPane.launchGlideTaskID`).
    var launchGlideTaskID: String? {
        if case .pane(let pane) = self { return pane.launchGlideTaskID }
        return nil
    }

    /// The same for a session whatever kind of row shows it (`PCodeUnread.key`).
    var key: String {
        switch self {
        case .pane(let pane): return PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
        case .dormant(let info), .recent(let info): return PCodeUnread.key(sessionID: info.id, paneID: nil)
        case .hosted(let hosted): return PCodeUnread.key(sessionID: hosted.id, paneID: nil)
        }
    }
}

/// A row as the unread rules see it.
struct PCodeUnreadCandidate: Equatable {
    let key: String
    /// When its latest response finished, if known.
    let finishedAt: Date?
    let unread: Bool
}

/// The sidebar's unread rules, as pure functions.
enum PCodeUnread {
    /// How long a session must stay selected in the key window before it counts as read.
    static let dwell: TimeInterval = 1.0

    /// A session's identity across row kinds: its session ID, else (a pane that has
    /// none yet) its pane.
    static func key(sessionID: String?, paneID: UUID?) -> String {
        if let sessionID, !sessionID.isEmpty { return "s:\(sessionID)" }
        if let paneID { return "p:\(paneID.uuidString)" }
        return ""
    }

    /// The unread filter's rows: every unread one plus `sticky` (the row opened from
    /// the list, kept until another is selected), oldest finished response first.
    /// A row with no date sorts last; ties keep sidebar order. Read state is not part
    /// of the sort, so a row does not move when it becomes read.
    static func filterOrder(_ candidates: [PCodeUnreadCandidate], sticky: String? = nil) -> [String] {
        var seen: Set<String> = []
        let shown = candidates.enumerated().filter { _, candidate in
            (candidate.unread || candidate.key == sticky) && seen.insert(candidate.key).inserted
        }
        return shown.sorted { lhs, rhs in
            switch (lhs.element.finishedAt, rhs.element.finishedAt) {
            case (let a?, let b?) where a != b: return a < b
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }.map(\.element.key)
    }

    /// The row that stays in the filtered list after a selection: the selected one if
    /// the list was showing it, else none.
    static func sticky(afterSelecting key: String?, shown: [String]) -> String? {
        guard let key, shown.contains(key) else { return nil }
        return key
    }

    /// The next (or previous) unread row after `current` in `order`, wrapping around.
    /// Nil when nothing but `current` is unread. With `current` not in `order`, the
    /// first (or last) unread row.
    static func neighbour(in order: [String], unread: Set<String>, current: String?, forward: Bool) -> String? {
        guard !order.isEmpty else { return nil }
        let count = order.count
        guard let current, let start = order.firstIndex(of: current) else {
            return forward ? order.first(where: unread.contains) : order.last(where: unread.contains)
        }
        for step in 1..<max(count, 1) {
            let index = forward ? (start + step) % count : (start - step + count) % count
            if unread.contains(order[index]) { return order[index] }
        }
        return nil
    }

    /// Whether a session viewed continuously since `viewedSince` has been read.
    static func dwellElapsed(viewedSince: Date?, now: Date, dwell: TimeInterval = PCodeUnread.dwell) -> Bool {
        guard let viewedSince else { return false }
        // A hair of slack: the timer that asks fires on the dwell itself.
        return now.timeIntervalSince(viewedSince) >= dwell - 0.05
    }

    /// Whether a response that just finished leaves its session read: only when the
    /// user is watching it and had nothing unread there already. (An earlier unread
    /// response waits for the dwell, a scroll to the end or a prompt.)
    static func finishedResponseStaysRead(viewed: Bool, alreadyUnread: Bool) -> Bool {
        viewed && !alreadyUnread
    }

    /// A count as a badge shows it: nothing at zero, capped at "99+".
    static func badgeLabel(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return count > 99 ? "99+" : String(count)
    }

    /// Spoken form of a count ("3 unread sessions").
    static func countDescription(_ count: Int) -> String {
        switch count {
        case ...0: return "No unread sessions"
        case 1: return "1 unread session"
        default: return "\(count) unread sessions"
        }
    }

    /// Result of reconciling saved sessions' turn counts against persisted last-seen turns.
    struct TurnReconciliation: Equatable {
        /// Sessions newly discovered to have unread responses.
        var newlyUnseen: Set<String> = []
        /// Updated per-session last-seen turn counts.
        var lastSeenTurns: [String: Int]
        /// Updated timestamps absorbed from `hosts/stopped/*.json`.
        var stoppedAbsorbed: [String: Double]
    }

    /// Whether a live host's `unseen` flag still stands (not already dismissed by Mark as Read
    /// for the same completed turn count).
    static func hostReportsUnseen(
        _ host: PCodeHostStatus,
        dismissedHostTurns: [String: Int]
    ) -> Bool {
        host.unseen && dismissedHostTurns[host.sessionID] != host.turns
    }

    /// Drop dismissed-host entries once a live host either cleared `unseen` (a client attached)
    /// or moved to a different turn count. Entries whose host is absent from `liveStatuses`
    /// stay until deleted or superseded so startup's initial empty snapshot and host idle-stop
    /// transitions never resurrect a dismissed unread badge.
    static func pruneDismissedHosts(
        _ dismissed: [String: Int],
        liveStatuses: [String: PCodeHostStatus]
    ) -> [String: Int] {
        dismissed.filter { id, turns in
            guard let host = liveStatuses[id] else { return true }
            return host.unseen && host.turns == turns
        }
    }

    /// Highest known completed turn count for a session when marking it read, combining disk
    /// history, live host metadata, row snapshot turns, and any prior `lastSeenTurns`.
    static func knownTurnCount(
        savedTurns: Int?,
        hostTurns: Int?,
        rowTurns: Int = 0,
        lastSeenTurns: Int?
    ) -> Int {
        max(savedTurns ?? 0, hostTurns ?? 0, rowTurns, lastSeenTurns ?? 0)
    }

    /// Record that a session was marked read, keeping `unseenIDs`, `lastSeenTurns`, and
    /// `dismissedHostTurns` consistent across live hosts, idle-stopped hosts, and disk history.
    static func applyMarkRead(
        sessionID: String,
        savedTurns: Int?,
        liveHost: PCodeHostStatus?,
        rowTurns: Int = 0,
        unseenIDs: inout Set<String>,
        lastSeenTurns: inout [String: Int],
        dismissedHostTurns: inout [String: Int]
    ) {
        let knownTurns = knownTurnCount(
            savedTurns: savedTurns,
            hostTurns: liveHost?.turns,
            rowTurns: rowTurns,
            lastSeenTurns: lastSeenTurns[sessionID]
        )
        if let host = liveHost {
            if host.unseen {
                dismissedHostTurns[sessionID] = host.turns
            } else {
                dismissedHostTurns[sessionID] = nil
            }
        } else if knownTurns > 0 {
            // Also remember the dismissed turn count when no live host is present so a
            // newly written `hosts/stopped/<id>.json` at the same turn cannot resurrect unread.
            dismissedHostTurns[sessionID] = max(dismissedHostTurns[sessionID] ?? 0, knownTurns)
        }
        lastSeenTurns[sessionID] = knownTurns
        unseenIDs.remove(sessionID)
    }

    /// Compare loaded saved sessions against `lastSeenTurns` and remembered stopped hosts so
    /// turns that finish while Pcode.app is down (or across restarts) reliably mark unread.
    static func reconcileTurnCounts(
        sessions: [(id: String, turns: Int)],
        lastSeenTurns: [String: Int],
        seeded: Bool,
        currentUnseen: Set<String>,
        viewedSessionID: String?,
        stoppedUnseen: [String: Double] = [:],
        stoppedAbsorbed: [String: Double] = [:],
        stoppedUnseenTurns: [String: Int] = [:],
        dismissedHostTurns: [String: Int] = [:]
    ) -> TurnReconciliation {
        var updatedTurns = lastSeenTurns
        var newlyUnseen: Set<String> = []
        var updatedStopped = stoppedAbsorbed

        if !seeded {
            for session in sessions {
                if currentUnseen.contains(session.id) {
                    updatedTurns[session.id] = max(0, session.turns - 1)
                } else {
                    updatedTurns[session.id] = session.turns
                }
            }
            // Seed pre-existing stopped-host files without flooding unread on first upgrade.
            for (id, updated) in stoppedUnseen {
                updatedStopped[id] = updated
            }
            return TurnReconciliation(
                newlyUnseen: newlyUnseen,
                lastSeenTurns: updatedTurns,
                stoppedAbsorbed: updatedStopped)
        }

        for session in sessions {
            if let seen = updatedTurns[session.id] {
                if session.turns > seen {
                    if session.id == viewedSessionID && !currentUnseen.contains(session.id) {
                        updatedTurns[session.id] = session.turns
                    } else {
                        newlyUnseen.insert(session.id)
                    }
                } else if session.turns < seen {
                    // Branch switch (`/tree`) or rewind lowered the turn count: clamp baseline.
                    updatedTurns[session.id] = session.turns
                }
            } else {
                // First time seeing this session on disk (e.g. created in a standalone CLI):
                // record its baseline without spuriously flagging it unread.
                updatedTurns[session.id] = currentUnseen.contains(session.id)
                    ? max(0, session.turns - 1)
                    : session.turns
            }
        }

        for (id, updated) in stoppedUnseen {
            guard updatedStopped[id] != updated else { continue }
            updatedStopped[id] = updated
            if let stoppedTurns = stoppedUnseenTurns[id],
               let dismissed = dismissedHostTurns[id],
               dismissed == stoppedTurns {
                continue
            }
            if id != viewedSessionID {
                newlyUnseen.insert(id)
            }
        }

        return TurnReconciliation(
            newlyUnseen: newlyUnseen,
            lastSeenTurns: updatedTurns,
            stoppedAbsorbed: updatedStopped)
    }
}

/// Where the transcript's "New" divider goes.
enum PCodeNewDivider {
    /// How much of a session's transcript the user had seen when they last left it:
    /// how many prompts it held, and whether the last one's turn had finished.
    struct Position: Equatable {
        let prompts: Int
        let complete: Bool

        init(prompts: Int, complete: Bool) {
            self.prompts = prompts
            self.complete = complete
        }

        /// As saved in defaults: "<prompts>:<1|0>".
        init?(encoded: String) {
            let parts = encoded.split(separator: ":")
            guard parts.count == 2, let prompts = Int(parts[0]), prompts >= 0,
                  parts[1] == "1" || parts[1] == "0" else { return nil }
            self.prompts = prompts
            self.complete = parts[1] == "1"
        }

        var encoded: String { "\(prompts):\(complete ? 1 : 0)" }
    }

    /// The index of the first row the user has not seen, given which rows are prompts,
    /// or nil when nothing is new or the position does not fit this transcript.
    ///
    /// Seen with its last turn finished: the next prompt starts the new part. Seen
    /// mid-turn: the new part is that turn's response, so it starts right after the
    /// last prompt seen.
    static func firstNewIndex(isPrompt: [Bool], seen: Position) -> Int? {
        guard seen.prompts > 0 else { return nil }
        var promptIndices: [Int] = []
        for (index, prompt) in isPrompt.enumerated() where prompt { promptIndices.append(index) }
        guard promptIndices.count >= seen.prompts else { return nil }
        if seen.complete {
            return promptIndices.count > seen.prompts ? promptIndices[seen.prompts] : nil
        }
        let next = promptIndices[seen.prompts - 1] + 1
        return next < isPrompt.count ? next : nil
    }

    /// Whether to scroll to the divider rather than stay at the bottom: only when
    /// what is new does not fit on screen below it.
    static func shouldScrollToDivider(dividerY: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat) -> Bool {
        guard viewportHeight > 0 else { return false }
        return contentHeight - dividerY > viewportHeight - 24
    }
}

// MARK: - Sidebar pieces

/// A small filled accent dot: the unread mark on a session row.
struct PCodeUnreadDot: View {
    var size: CGFloat = 7

    var body: some View {
        Circle()
            .fill(Color.accentColor)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// An unread count in a small capsule (folder headers, the Unread toggle).
struct PCodeUnreadCountPill: View {
    let count: Int
    /// On an accent fill (the toggle when on) rather than tinted.
    var prominent = false

    var body: some View {
        if let label = PCodeUnread.badgeLabel(count) {
            Text(label)
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(prominent ? Color.white : Color.accentColor)
                .padding(.horizontal, 5)
                .frame(minWidth: 16, minHeight: 15)
                .background(
                    Capsule().fill(prominent ? Color.white.opacity(0.24) : Color.accentColor.opacity(0.16))
                )
                .fixedSize()
                .accessibilityLabel(PCodeUnread.countDescription(count))
        }
    }
}

/// The sidebar's `Unread` filter toggle with its count.
struct PCodeUnreadFilterToggle: View {
    /// `full` names the filter ("Unread 4"); `compact`, for narrow sidebars, is the
    /// filter icon and the count.
    enum Style {
        case full
        case compact
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let count: Int
    let isOn: Bool
    var style: Style = .full
    let action: () -> Void
    @State private var hovering = false

    /// Off with nothing unread there is nothing to filter to; on, it must still turn off.
    private var enabled: Bool { isOn || count > 0 }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                switch style {
                case .full:
                    Text("Unread")
                        .font(.system(size: 11, weight: .medium))
                        .fixedSize()
                case .compact:
                    Image(systemName: isOn ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .font(.system(size: 11, weight: .medium))
                }
                PCodeUnreadCountPill(count: count, prominent: isOn)
            }
            .foregroundStyle(isOn ? Color.white : (enabled ? Color.primary.opacity(0.88) : Color.secondary.opacity(0.85)))
            .padding(.leading, style == .full ? 8 : 6)
            .padding(.trailing, count > 0 ? 4 : (style == .full ? 8 : 6))
            .frame(height: 22)
            .fixedSize()
            .background(
                Capsule().fill(
                    isOn
                        ? Color.accentColor
                        : Color.primary.opacity(hovering && enabled ? 0.12 : 0.07))
            )
            .overlay(
                Capsule().strokeBorder(
                    Color.primary.opacity(isOn ? 0 : 0.08),
                    lineWidth: 0.5
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovering = $0 }
        .animation(PCodeMotion.micro(reduceMotion: reduceMotion), value: isOn)
        .animation(PCodeMotion.micro(reduceMotion: reduceMotion), value: hovering)
        .help(isOn ? "Show all sessions" : (count > 0 ? "Show only unread sessions" : "No unread sessions"))
        .accessibilityLabel("Unread filter")
        .accessibilityValue("\(isOn ? "On" : "Off"), \(PCodeUnread.countDescription(count))")
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
    }
}

/// The unread filter with nothing left in it.
struct PCodeUnreadEmptyState: View {
    let onShowAll: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 2)
            Text("All caught up")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.85))
            Text("No unread sessions")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Show All Sessions", action: onShowAll)
                .buttonStyle(.link)
                .font(.caption)
                .padding(.top, 6)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.top, 56)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Menu

/// The app menu's Next/Previous Unread and Mark as Unread/Read items. They target this
/// object rather than the responder chain, so they work whichever view has the keyboard.
final class PCodeUnreadMenu: NSObject, NSMenuItemValidation {
    static let shared = PCodeUnreadMenu()
    static let nextTitle = "Next Unread"
    static let previousTitle = "Previous Unread"
    static let markUnreadTitle = "Mark as Unread"
    static let markReadTitle = "Mark as Read"

    /// Add the unread navigation and toggle items to the Window menu, once.
    func install(in windowMenu: NSMenu) {
        guard !windowMenu.items.contains(where: { $0.action == #selector(nextUnread(_:)) }) else { return }
        // ⌃⌘U and ⌃⌘⇧U: free in the app's menus and in Ghostty's default bindings.
        let next = NSMenuItem(title: Self.nextTitle, action: #selector(nextUnread(_:)), keyEquivalent: "u")
        next.keyEquivalentModifierMask = [.command, .control]
        next.target = self
        let previous = NSMenuItem(
            title: Self.previousTitle, action: #selector(previousUnread(_:)), keyEquivalent: "u")
        previous.keyEquivalentModifierMask = [.command, .control, .shift]
        previous.target = self
        // ⌥⌘U: free in the app's menus and in Ghostty's default bindings.
        let toggleUnread = NSMenuItem(
            title: Self.markUnreadTitle, action: #selector(toggleUnread(_:)), keyEquivalent: "u")
        toggleUnread.keyEquivalentModifierMask = [.command, .option]
        toggleUnread.target = self
        windowMenu.addItem(.separator())
        windowMenu.addItem(next)
        windowMenu.addItem(previous)
        windowMenu.addItem(toggleUnread)
    }

    private var workspace: PCodeWorkspace? { PCodeWorkspaceController.existing?.workspace }

    @objc func nextUnread(_ sender: Any?) {
        workspace?.selectUnread(forward: true)
    }

    @objc func previousUnread(_ sender: Any?) {
        workspace?.selectUnread(forward: false)
    }

    @objc func toggleUnread(_ sender: Any?) {
        workspace?.toggleSelectedUnread()
    }

    static func toggleTitle(isUnread: Bool) -> String {
        isUnread ? markReadTitle : markUnreadTitle
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let workspace else { return false }
        if menuItem.action == #selector(toggleUnread(_:)) {
            guard workspace.window?.isKeyWindow == true,
                  workspace.canToggleSelectedUnread,
                  let pane = workspace.selectedPane
            else {
                menuItem.title = Self.markUnreadTitle
                return false
            }
            menuItem.title = Self.toggleTitle(isUnread: pane.unseen)
            return true
        }
        return true
    }
}
