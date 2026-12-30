import AppKit

/// To Do's Mark All Done.
extension Workspace {
    /// Change the sidebar's view by hand. To Do starts with an offer to clear it: what
    /// collected there since it was last used was never up for deciding.
    func chooseSidebarView(_ mode: SidebarGroupMode) {
        guard sidebarList.groupMode != mode else { return }
        sidebarList.setGroupMode(mode)
        guard mode == .todo else { return }
        // Once the menu has closed and the view has its rows.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.sidebarList.groupMode == .todo, !self.sidebarList.rowsToMarkDone.isEmpty
            else { return }
            self.offerFreshStart()
        }
    }

    func confirmMarkAllDone() { askToMarkAllDone(startingFresh: false) }
    func offerFreshStart() { askToMarkAllDone(startingFresh: true) }

    /// Ask, then mark done what the question was about.
    private func askToMarkAllDone(startingFresh: Bool) {
        let facts = rowFacts
        let rows = sidebarList.rowsToMarkDone
        guard !rows.isEmpty, let window = alertWindow else { return NSSound.beep() }
        let asked = Dictionary(
            rows.map { ($0.key, facts.responseDate(for: $0)) }, uniquingKeysWith: { first, _ in first })
        let unread = rows.count { facts.isUnread($0) }
        let read = unread == 0 ? "" : " \(unread) unread \(unread == 1 ? "reply is" : "replies are") marked as read."
        let alert = NSAlert()
        let count = rows.count == 1 ? "1 session" : "\(rows.count) sessions"
        let staying = " Sessions that are pinned, waiting on you or hold an unsent message stay where they are."
        if startingFresh {
            alert.messageText = "Start fresh?"
            alert.informativeText = "Mark \(rows.count == 1 ? "" : "all ")\(count) done and start with an empty "
                + "list. (You can still open them from Done, at the bottom of the sidebar.)\(read)\(staying)"
        } else {
            alert.messageText = "Mark \(count) done?"
            alert.informativeText = "They move to Done.\(read)\(staying)"
        }
        alert.addButton(withTitle: "Mark All Done")
        // Escape keeps them only when named Cancel, or told so.
        alert.addButton(withTitle: startingFresh ? "Keep Them" : "Cancel").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] in
            if $0 == .alertFirstButtonReturn { self?.markAllDone(asked: asked) }
        }
    }

    /// `asked` holds each session's row key and last reply. One that has replied since the
    /// question, or no longer qualifies, is left alone.
    func markAllDone(asked: [String: Date?]) {
        let facts = rowFacts
        let rows = sidebarList.rowsToMarkDone.filter { row in
            asked[row.key].map { $0 == facts.responseDate(for: row) } ?? false
        }
        for row in rows {
            if let id = row.sessionID { settle(true, row: row, id: id) }
        }
        resources.sessionHistory.setDone(
            Dictionary(rows.compactMap(\.sessionID).map { ($0, true) }, uniquingKeysWith: { first, _ in first }))
    }
}
