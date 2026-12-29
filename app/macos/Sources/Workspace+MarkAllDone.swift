import AppKit

/// To Do's Mark All Done.
extension Workspace {
    /// Ask, then mark done what the question was about.
    func confirmMarkAllDone() {
        let facts = rowFacts
        let rows = sidebarList.rowsToMarkDone
        guard !rows.isEmpty, let window = alertWindow else { return AlertSound.play() }
        let asked = Dictionary(
            rows.map { ($0.key, facts.responseDate(for: $0)) }, uniquingKeysWith: { first, _ in first })
        let unread = rows.count { facts.isUnread($0) }
        let read = unread == 0 ? "" : " \(unread) unread \(unread == 1 ? "reply is" : "replies are") marked as read."
        let alert = NSAlert()
        alert.messageText = "Mark \(rows.count == 1 ? "1 session" : "\(rows.count) sessions") done?"
        alert.informativeText = "They move to Done.\(read) Sessions that are pinned, waiting on you or hold an "
            + "unsent message stay where they are."
        alert.addButton(withTitle: "Mark All Done")
        alert.addButton(withTitle: "Cancel")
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
        resources.sessionHistory.markDone(rows.compactMap(\.sessionID))
    }
}
