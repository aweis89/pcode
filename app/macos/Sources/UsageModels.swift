import Foundation

/// Decoded payload from `pcode --usage-json <provider>`.
struct ProviderUsage: Equatable, Codable {
    let provider: String
    let windows: [UsageWindow]
    let groups: [UsageGroup]?
    let email: String?
    /// Where the provider shows this plan's usage, when it doesn't tell pcode (ChatGPT).
    let manageURL: URL?
    /// Short guidance beside `manageURL` (for example how to enable live meters via `codex login`).
    let manageHint: String?

    private enum CodingKeys: String, CodingKey {
        case provider, windows, groups, email
        case manageURL = "manage_url", manageHint = "manage_hint"
    }

    init(
        provider: String, windows: [UsageWindow], groups: [UsageGroup]? = nil,
        email: String? = nil, manageURL: URL? = nil, manageHint: String? = nil
    ) {
        self.provider = provider; self.windows = windows; self.groups = groups
        self.email = email; self.manageURL = manageURL; self.manageHint = manageHint
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        provider = try values.decode(String.self, forKey: .provider)
        windows = try values.decode([UsageWindow].self, forKey: .windows)
        groups = try values.decodeIfPresent([UsageGroup].self, forKey: .groups)
        email = try values.decodeIfPresent(String.self, forKey: .email)
        let rawURL = try values.decodeIfPresent(String.self, forKey: .manageURL)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let rawURL, !rawURL.isEmpty, let parsed = URL(string: rawURL),
           parsed.scheme?.lowercased() == "https" {
            manageURL = parsed
        } else {
            manageURL = nil
        }
        let rawHint = try values.decodeIfPresent(String.self, forKey: .manageHint)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        manageHint = rawHint.flatMap { $0.isEmpty ? nil : $0 }
    }

    static func normalizedEmail(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var displayEmail: String? {
        Self.normalizedEmail(email)
    }

    var hasLimits: Bool {
        if !windows.isEmpty { return true }
        return groups?.contains(where: { !$0.windows.isEmpty }) ?? false
    }

    /// The quota windows that apply to `model` (selecting the matching group for Antigravity).
    func windows(forModel model: String) -> [UsageWindow] {
        group(forModel: model)?.windows ?? windows
    }

    func group(forModel model: String, fallback: Bool = true) -> UsageGroup? {
        if provider == "antigravity", let groups, !groups.isEmpty {
            // Antigravity claude/gpt-vs-gemini family mapping is mirrored in
            // `src/pcode/implementation_routing.py` (Python); keep in sync.
            let modelName = SessionMetadataDisplay.splitModel(model).name.lowercased()
            if modelName.contains("claude") || modelName.contains("gpt") {
                if let match = groups.first(where: \.isClaudeOrGPT), !match.windows.isEmpty {
                    return match
                }
            } else if modelName.contains("gemini") {
                if let match = groups.first(where: { $0.name.lowercased().contains("gemini") }),
                   !match.windows.isEmpty {
                    return match
                }
            }
            return fallback ? groups.first(where: { !$0.windows.isEmpty }) : nil
        }
        return nil
    }

    /// Windows that drive the title-bar gauge's warning tint: omits `extra_usage` overage rows
    /// when primary rate-limit windows are already shown, while keeping enterprise
    /// `monthly` spend limits when they are the sole limit.
    func titleBarWindows(forModel model: String) -> [UsageWindow] {
        let all = windows(forModel: model)
        let primary = all.filter { $0.key != "extra_usage" }
        return primary.isEmpty ? all : primary
    }
}

/// What one quota window looked like at its last real sync, used to project its percentage
/// forward from local ledger spend until the next sync.
///
/// The rate (quota points per dollar of API-equivalent spend) is learned from the syncs
/// themselves: the whole window's `percent / cost`, capped by the change between two syncs of
/// the same window. Both overstate the rate when the quota is also spent outside pcode, so the
/// smaller one is used; the next sync corrects any drift either way.
struct UsageBaseline: Equatable, Codable {
    let resetAt: Double
    let percent: Int
    /// Ledger cost (USD) inside the window at the sync.
    let cost: Double
    let rate: Double?

    /// Below these, integer percentages and tiny spends make the ratio mostly rounding noise.
    static let minimumPercent = 3
    static let minimumDeltaPercent = 2
    static let minimumCost = 0.05
    /// Enough spend between two syncs that a flat percentage is itself evidence of a low rate.
    static let minimumDeltaCost = 0.5
    /// Reset times parsed from Claude's text can shift between syncs of the same window.
    static let sameWindowTolerance: Double = 3600

    static func synced(percent: Int, resetAt: Double, cost: Double, previous: UsageBaseline?) -> UsageBaseline {
        let sameWindow = previous.map { abs($0.resetAt - resetAt) < sameWindowTolerance } ?? false
        // Saturated windows (e.g. continuing on extra usage at 100%) grow spend with zero
        // percent change; keep the learned rate instead of letting overage crush it toward 0.
        if percent >= 100 {
            return UsageBaseline(resetAt: resetAt, percent: percent, cost: cost, rate: previous?.rate)
        }
        let windowRate = percent >= minimumPercent && cost >= minimumCost ? Double(percent) / cost : nil
        var deltaRate: Double?
        if sameWindow, let previous {
            let deltaPercent = percent - previous.percent
            let deltaCost = cost - previous.cost
            if deltaPercent >= 0 && deltaCost >= minimumCost
                && (deltaPercent >= minimumDeltaPercent || deltaCost >= minimumDeltaCost) {
                // Half a point stands in for "under one": the percentage is rounded.
                deltaRate = max(Double(deltaPercent), 0.5) / deltaCost
            }
        }
        let rate: Double?
        if let deltaRate {
            rate = [windowRate, deltaRate].compactMap { $0 }.min()
        } else if sameWindow {
            // An idle or external-only sync has no pcode delta to learn from; never let an
            // inflated whole-window ratio raise a lower rate already learned in this window.
            rate = [windowRate, previous?.rate].compactMap { $0 }.min()
        } else {
            // Fresh window: use its own ratio once it has enough spend, else carry the last rate.
            rate = windowRate ?? previous?.rate
        }
        return UsageBaseline(resetAt: resetAt, percent: percent, cost: cost, rate: rate)
    }

    /// Projected percentage given the window's ledger cost now, or nil when nothing has moved.
    func estimate(cost current: Double) -> Int? {
        guard percent < 100,
              let rate, rate.isFinite, rate > 0,
              current.isFinite, cost.isFinite
        else { return nil }
        let rawAdded = (current - cost) * rate
        guard rawAdded.isFinite, rawAdded > 0 else { return nil }
        let headroom = max(0, 100 - percent)
        let added = Int(min(Double(headroom), rawAdded.rounded()))
        guard added > 0 else { return nil }
        return percent + added
    }
}
