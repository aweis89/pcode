import Foundation
import SwiftUI

/// Independent of *when* automated delivery counts as done. Required reviews
/// stop before shipping, whether the Board normally tracks a push or a merge.
enum PCodeReviewMode: String, Codable, CaseIterable, Sendable {
    case automatic, local, pullRequest

    var title: String {
        switch self {
        case .automatic: return "Follow completion rules"
        case .local: return "Review changes before merge"
        case .pullRequest: return "Review GitHub PR before merge"
        }
    }
}

struct PCodeWorkSnapshot: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case done, waiting, review, blocked, manual

        var needsAction: Bool { self == .review || self == .blocked }
        var tint: Color {
            switch self {
            case .done: return .green
            case .review: return .accentColor
            case .blocked: return .orange
            case .manual, .waiting: return .secondary
            }
        }
        var label: String {
            switch self {
            case .done: return "Done"
            case .waiting: return "Waiting"
            case .review: return "Review"
            case .blocked: return "Blocked"
            case .manual: return "Manual"
            }
        }
        var symbol: String {
            switch self {
            case .done: return "checkmark.circle.fill"
            case .waiting: return "clock"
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

    var showsChange: Bool { source != .session || status.needsAction }

    var prURL: URL? {
        guard source == .pullRequest, let link = URL(string: url), link.scheme == "https",
              link.host == "github.com", link.user == nil, link.password == nil else { return nil }
        return link
    }
}

struct PCodeReviewItem: Equatable, Identifiable, Sendable {
    let project: String
    let title: String
    let snapshot: PCodeWorkSnapshot
    let checkedAt: Date
    var id: String { snapshot.sessionID }
}

struct PCodeReviewDetail: Decodable, Sendable {
    let patch: String
    let truncated: Bool
    let since: String
}

struct PCodeReviewTarget: Identifiable, Equatable {
    let id: String
}
