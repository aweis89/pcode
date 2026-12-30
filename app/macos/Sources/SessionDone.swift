import Foundation

/// What was last decided about whether a session is done, for the To Do view.
/// Done is lighter than archived: the session stays listed and searchable, and its next
/// turn brings it back.
struct DoneMark: Codable, Equatable {
    var done: Bool
    var at: Date
    /// The session's turn count then. A later turn outdates a done mark; a rename or a
    /// background save, which also touch `updated`, doesn't.
    var turns: Int
    /// Set by a setting (its change was delivered, or its reply was read), not by the user.
    var automatic = false
    /// It already needed the user when they marked it done. A blocker that comes up later
    /// brings the session back. Nil until its first check, which settles it.
    var needsAction: Bool? = false
    /// The delivered change last acted on, so one delivery marks a session done only once.
    var delivery: String?
}

/// The button a row offers in the To Do view.
enum DoneAction: Equatable {
    case markDone, reopen
    /// Status's version of Mark Done, on unread rows.
    case markRead

    /// Whether it puts the session away.
    var finishes: Bool { self != .reopen }

    var title: String {
        switch self {
        case .markDone: return "Mark Done"
        case .reopen: return "Move to To Do"
        case .markRead: return "Mark as Read"
        }
    }

    var symbol: String {
        switch self {
        case .markDone: return "checkmark.circle"
        case .reopen: return "arrow.uturn.backward"
        case .markRead: return SidebarRowLayout.markReadSymbol
        }
    }

    /// The row button's: a box to tick, a ticked one that shows what a click undoes, or an
    /// envelope that opens.
    func symbol(hovered: Bool) -> String {
        switch self {
        case .markDone: return hovered ? "checkmark.circle.fill" : "checkmark.circle"
        case .markRead: return hovered ? SidebarRowLayout.markReadSymbol : "envelope"
        case .reopen: return hovered ? "arrow.uturn.backward.circle" : "checkmark.circle.fill"
        }
    }
}

/// The To Do view's rules, as pure functions.
enum SessionDone {
    /// Days without activity before a session counts as done, 0 for never: work can wait on
    /// others for longer than any of them.
    static let quietDayOptions = [0, 1, 3, 7, 14]
    static let defaultQuietDays = 0
    /// How long Tidy Up waits, and auto-done once turned on without a number of days.
    static let tidyDays = 3

    static func quietDays(_ saved: Int) -> Int {
        quietDayOptions.contains(saved) ? saved : defaultQuietDays
    }

    static func title(quietDays: Int) -> String {
        quietDays == 0 ? "Never" : quietDays == 1 ? "1 Day" : "\(quietDays) Days"
    }

    /// Running, waiting and failed sessions are never done. Unread has no say: it is a state of
    /// its own, so that reading a session never moves it. Otherwise the user's own
    /// mark wins, even over a pin, until something new needs them; the automatic rules leave alone anything still in use.
    static func isDone(
        mark: DoneMark?, turns: Int, activity: SessionPane.Activity, runningCommands: Int = 0,
        isPinned: Bool = false, needsAction: Bool = false, isHeld: Bool = false,
        lastActivity: Date?, now: Date, quietDays: Int
    ) -> Bool {
        guard activity == .idle else { return false }
        let marked = mark.map { $0.done && turns <= $0.turns } ?? false
        if marked, let mark, !mark.automatic, !needsAction || mark.needsAction != false { return true }
        guard !isPinned, !needsAction, runningCommands == 0 else { return false }
        // Going quiet says nothing about one that may still need the user (`SidebarRowFacts.hold`).
        return marked || !isHeld && !isRecent(mark: mark, lastActivity: lastActivity, now: now, quietDays: quietDays)
    }

    /// Used, marked or reopened within the quiet period, which never ends when it is 0 days.
    static func isRecent(mark: DoneMark?, lastActivity: Date?, now: Date, quietDays: Int) -> Bool {
        guard quietDays > 0 else { return true }
        guard let last = [mark?.at, lastActivity].compactMap({ $0 }).max() else { return false }
        return now.timeIntervalSince(last) <= TimeInterval(quietDays) * 86_400
    }

    /// `marks` with one for every session that counts as done after `quietDays`, for when that
    /// rule is turned off: what it had put away stays away. It never took those `held`.
    static func keepingQuiet(
        _ marks: [String: DoneMark], sessions: some Sequence<SessionInfo>, held: Set<String> = [], quietDays: Int,
        now: Date
    ) -> [String: DoneMark] {
        var marks = marks
        for info in sessions where !held.contains(info.id) {
            let current = marks[info.id]
            if let current, current.done, info.turns <= current.turns { continue }
            guard !isRecent(mark: current, lastActivity: info.updatedDate, now: now, quietDays: quietDays)
            else { continue }
            // Automatic, so pins and what needs the user stay in To Do as they did. Dated by
            // its last use, so Done keeps its order.
            marks[info.id] = DoneMark(
                done: true, at: info.updatedDate ?? .distantPast, turns: info.turns, automatic: true,
                delivery: current?.delivery)
        }
        return marks
    }

    /// The mark a delivered change leaves, or nil to keep `current`: this delivery was already
    /// acted on, or the user has decided since it landed.
    static func delivered(
        _ change: String, at date: Date, turns: Int, current: DoneMark?
    ) -> DoneMark? {
        if let current {
            guard current.delivery != change, current.automatic || current.at < date else { return nil }
            // Still done by the user's own hand, which also holds for a pinned session.
            if current.done, !current.automatic, turns <= current.turns { return nil }
        }
        return DoneMark(done: true, at: date, turns: turns, automatic: true, delivery: change)
    }
}
