import Foundation
import SwiftUI

/// Independent of *when* automated delivery counts as done. Required reviews
/// stop before shipping, whether the Board normally tracks a push or a merge.
enum ReviewMode: String, Codable, CaseIterable, Sendable {
    case automatic, local, pullRequest

    var title: String {
        switch self {
        case .automatic: return "Follow completion rules"
        case .local: return "Review changes before merge"
        case .pullRequest: return "Review GitHub PR before merge"
        }
    }
}

struct WorkSnapshot: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case done, waiting, unverified, review, blocked, manual

        var pendingVerification: Bool { self == .waiting || self == .unverified }
        var needsAction: Bool { self == .review || self == .blocked }
        var tint: Color {
            switch self {
            case .done: return .pcodeSuccess
            case .review: return .pcodeAttention
            case .blocked: return .pcodeAttention
            case .manual, .waiting, .unverified: return .secondary
            }
        }
        var label: String {
            switch self {
            case .done: return "Done"
            case .waiting: return "Waiting"
            case .unverified: return "Unverified"
            case .review: return "Review"
            case .blocked: return "Blocked"
            case .manual: return "Manual"
            }
        }
        var symbol: String {
            switch self {
            case .done: return "checkmark.circle.fill"
            case .waiting: return "clock"
            case .unverified: return "questionmark.circle"
            case .review: return "eye"
            case .blocked: return "exclamationmark.triangle.fill"
            case .manual: return "hand.raised"
            }
        }
    }

    enum Source: String, Codable, Sendable { case session, local, pullRequest }
    let sessionID: String
    var status: Status
    let reason: String
    var source: Source = .session
    var branch = ""
    var base = ""
    var head = ""
    var baseOID = ""
    var revision = ""
    var url = ""
    var number = 0
    var title = ""
    var checks = ""
    var reviews = ""
    var viewer: String?
    var deliveryID: String?
    var canMerge = false
    var canAccept = false
    var changeID: String?
    var workItemID: String?
    var paths: [String]?
    var prAuthor: String?
    var prState: String?
    var prDraft: Bool?
    var remoteBaseOID: String?
    var changedAt: Double?
    var changes: [WorkSnapshot]?

    /// What a dismissed warning was about: a different problem warns again.
    var warningToken: String { "\(status.rawValue):\(reason)" }

    /// Earlier changes are delivery receipts. Only the current change can still be open.
    var isDeliveredChange: Bool { status == .done && source != .session }

    var showsChange: Bool { source != .session || status.needsAction || status == .unverified }

    // A GitHub approval and a request for the user's decision in Pcode are independent.
    var githubReviewLabel: String {
        switch reviews {
        case "APPROVED": return "Approved on GitHub"
        case "REVIEW_REQUIRED": return "Approval required on GitHub"
        case "CHANGES_REQUESTED": return "Changes requested on GitHub"
        case "NONE": return "No GitHub review decision"
        case "": return ""
        default: return "GitHub review: \(reviews)"
        }
    }

    var checksLabel: String {
        switch checks {
        case "SUCCESS": return "Checks passed"
        case "PENDING", "EXPECTED": return "Checks pending"
        case "FAILURE", "ERROR": return "Checks failed"
        case "NONE": return "No checks reported"
        case "Actions: PENDING": return "Actions pending"
        case "SUCCESS · Actions: SUCCESS": return "Checks and Actions passed"
        case "NONE · Actions: SUCCESS": return "Actions passed"
        case "": return ""
        default: return "Checks: \(checks)"
        }
    }

    var prURL: URL? {
        guard source == .pullRequest, let link = URL(string: url), link.scheme == "https",
              link.host == "github.com", link.user == nil, link.password == nil else { return nil }
        return link
    }
}

struct ReviewItem: Equatable, Identifiable, Sendable {
    let project: String
    let title: String
    let snapshot: WorkSnapshot
    let checkedAt: Date
    var id: String { snapshot.sessionID }
    var changeKey: String { snapshot.changeID.map { "\(id):\($0)" } ?? id }
}

struct ReviewDetail: Decodable, Sendable {
    let patch: String
    let truncated: Bool
    let since: String
}

struct ReviewTarget: Identifiable, Equatable {
    let id: String
}
