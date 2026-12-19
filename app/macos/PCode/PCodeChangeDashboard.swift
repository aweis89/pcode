import Foundation

/// One row per change, not per session. The same PR can be discovered by
/// several sessions; prefer an outstanding decision over an older receipt.
struct PCodeChangeDashboard {
    enum Group: String {
        case review = "Ready for review"
        case intervention = "Needs intervention"
        case waiting = "Waiting"
        case delivered = "Delivered"
        case unverified = "Unverified"

        init(_ status: PCodeWorkSnapshot.Status) {
            switch status {
            case .review: self = .review
            case .blocked: self = .intervention
            case .waiting: self = .waiting
            case .done: self = .delivered
            case .manual, .unverified: self = .unverified
            }
        }
    }

    private let groups: [Group: [PCodeReviewItem]]

    init(items: [PCodeReviewItem], query: String) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = items.filter { $0.matchesSessionWork(term) }.sorted {
            if $0.snapshot.status.needsAction != $1.snapshot.status.needsAction {
                return $0.snapshot.status.needsAction
            }
            if $0.checkedAt != $1.checkedAt { return $0.checkedAt > $1.checkedAt }
            return $0.changeKey < $1.changeKey
        }
        groups = Dictionary(grouping: Self.unique(matching)) { Group($0.snapshot.status) }
    }

    subscript(group: Group) -> [PCodeReviewItem] { groups[group] ?? [] }

    /// Preserve the caller's order (review queue priority vs. newest first).
    static func unique(_ items: [PCodeReviewItem], excludingPRs: Set<String> = []) -> [PCodeReviewItem] {
        var changes = Set<String>()
        var prs = excludingPRs
        return items.filter { item in
            guard changes.insert(item.changeKey).inserted else { return false }
            guard let pr = PCodePastPR.liveID(item.snapshot) else { return true }
            return prs.insert(pr).inserted
        }
    }
}

extension PCodeReviewItem {
    func matchesSessionWork(_ query: String) -> Bool {
        guard snapshot.showsChange else { return false }
        if query.isEmpty { return true }
        let labels = [id, title, project, snapshot.title, snapshot.reason, snapshot.branch,
                      snapshot.base, snapshot.head, snapshot.status.label, snapshot.checksLabel,
                      snapshot.githubReviewLabel, PCodeChangeDashboard.Group(snapshot.status).rawValue,
                      snapshot.url, PCodePastPR.liveID(snapshot) ?? "", snapshot.prState ?? "",
                      snapshot.prAuthor ?? "", snapshot.prDraft == true ? "Draft" : "",
                      snapshot.number > 0 ? "#\(snapshot.number)" : "", snapshot.workItemID ?? ""]
        return labels.contains { $0.localizedCaseInsensitiveContains(query) }
            || snapshot.paths?.contains { $0.localizedCaseInsensitiveContains(query) } == true
    }
}
