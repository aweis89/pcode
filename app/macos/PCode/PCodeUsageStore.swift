import Combine
import Foundation

/// How a quota window's usage compares with spending it evenly until the reset.
enum PCodeUsagePace: Equatable {
    case onTrack
    case over
    case wellOver

    /// Percentage points above even pace at which usage counts as `over` / `wellOver`.
    static let overMargin = 5
    static let wellOverMargin = 15
    /// Below this much used, a lead over even pace is one early burst, not a trend.
    static let minimumUsed = 25
}

/// One quota window (e.g. `5h`, `wk`, or `monthly`) for a subscription or spend-capped provider.
struct PCodeUsageWindow: Equatable, Codable, Identifiable {
    let key: String
    let label: String
    let usedPercent: Int
    let resetAt: Double?
    let usedAmount: Double?
    let limitAmount: Double?
    let currency: String?
    let apiEquivalentUSD: Double?
    let apiEquivalentPartial: Bool?

    var id: String { key }

    init(
        key: String,
        label: String,
        usedPercent: Int,
        resetAt: Double? = nil,
        usedAmount: Double? = nil,
        limitAmount: Double? = nil,
        currency: String? = nil,
        apiEquivalentUSD: Double? = nil,
        apiEquivalentPartial: Bool? = nil
    ) {
        self.key = key
        self.label = label
        self.usedPercent = usedPercent
        self.resetAt = resetAt
        self.usedAmount = usedAmount
        self.limitAmount = limitAmount
        self.currency = currency
        self.apiEquivalentUSD = apiEquivalentUSD
        self.apiEquivalentPartial = apiEquivalentPartial
    }

    private enum CodingKeys: String, CodingKey {
        case key
        case label
        case usedPercent = "used_percent"
        case resetAt = "reset_at"
        case usedAmount = "used_amount"
        case limitAmount = "limit_amount"
        case currency
        case apiEquivalentUSD = "api_equivalent_usd"
        case apiEquivalentPartial = "api_equivalent_partial"
    }

    /// True when this window represents a currency-denominated spend limit (e.g. Enterprise monthly cap).
    var isSpendLimit: Bool {
        guard let usedAmount, let limitAmount else { return false }
        return usedAmount.isFinite && limitAmount.isFinite && usedAmount >= 0 && limitAmount > 0
    }

    private var isMonthlyWindow: Bool {
        key == "monthly" || key == "extra_usage"
    }

    /// Fractional fill ratio (0...1) for progress bars, preserving tiny non-zero spend slivers.
    var fillRatio: Double {
        if isSpendLimit, let usedAmount, let limitAmount {
            return min(1.0, max(0.0, usedAmount / limitAmount))
        }
        return min(1.0, max(0.0, Double(usedPercent) / 100.0))
    }

    /// Label shown in the titlebar pill. For the weekly window, replaces the static `wk`
    /// with the compact time remaining until reset (e.g. `6d5h`) when `resetAt` is in the future.
    func displayLabel(now: Date = Date()) -> String {
        countdownLabel(now: now) ?? label
    }

    /// Prefix label shown before `titleBarValue` in the titlebar pill (omitted for spend limits,
    /// where `$5.23/$800` is already self-explanatory).
    func titleBarLabel(verbose: Bool, now: Date = Date()) -> String? {
        if isSpendLimit { return nil }
        return verbose ? displayLabel(now: now) : countdownLabel(now: now)
    }

    /// Primary value shown in the titlebar pill (`$5.23/$800` / `$5/$800` for spend limits, else `N%`).
    func titleBarValue(verbose: Bool) -> String {
        guard isSpendLimit, let usedAmount, let limitAmount else {
            return "\(usedPercent)%"
        }
        return Self.formatSpendCompact(
            used: usedAmount,
            limit: limitAmount,
            currency: currency,
            verbose: verbose)
    }

    /// Secondary spend breakdown shown below the bar in the usage popover (e.g. `$5.23 of $800.00`).
    var spendDescription: String? {
        guard isSpendLimit, let usedAmount, let limitAmount else { return nil }
        let usedText = Self.formatMoney(usedAmount, currency: currency)
        let limitText = Self.formatMoney(limitAmount, currency: currency)
        return "\(usedText) of \(limitText)"
    }

    /// Estimated standard API credit cost for pcode usage inside this subscription window
    /// (e.g. `~$142.30 API value`), shown below the bar in the usage card.
    func apiEquivalentDescription(now: Date = Date()) -> String? {
        guard !isSpendLimit, !hasReset(now: now) else { return nil }
        guard let amount = apiEquivalentUSD, amount.isFinite, amount > 0 else { return nil }
        let suffix = (apiEquivalentPartial == true) ? "+" : ""
        if amount < 0.01 {
            return "<$0.01\(suffix) API value"
        }
        return "~\(Self.formatMoney(amount, currency: "USD"))\(suffix) API value"
    }

    /// Combined hover tooltip for a window row (pace plus API-value provenance when shown).
    func rowTooltip(now: Date = Date()) -> String {
        var parts: [String] = []
        if let pace = paceDescription(now: now) {
            parts.append(pace)
        }
        if apiEquivalentDescription(now: now) != nil {
            if apiEquivalentPartial == true {
                parts.append("Estimated standard API cost for pcode usage in this window (some models unpriced)")
            } else {
                parts.append("Estimated standard API cost for pcode usage in this window")
            }
        }
        return parts.joined(separator: " · ")
    }

    /// The weekly window's compact time until reset (e.g. `6d5h`); nil for other windows
    /// and without a future reset.
    func countdownLabel(now: Date = Date()) -> String? {
        guard key == "weekly", let resetAt else { return nil }
        return Self.compactDuration(resetAt - now.timeIntervalSince1970)
    }

    /// Human-readable window name for the usage popover.
    var popoverLabel: String {
        switch key {
        case "5h": return "Session (5h)"
        case "weekly": return "Weekly"
        case "monthly": return "Monthly limit"
        case "extra_usage": return "Extra usage"
        default: return label
        }
    }

    /// Reset text for the usage popover (`resets Dec 31` for monthly limits > 24h away,
    /// otherwise `resets in 2h 14m`).
    func resetDescription(now: Date = Date(), timeZone: TimeZone = .current) -> String? {
        guard let resetAt, resetAt.isFinite else { return nil }
        let remaining = resetAt - now.timeIntervalSince1970
        guard remaining > 0 else { return nil }
        if isMonthlyWindow, remaining > 86_400 {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let style = Date.FormatStyle(
                locale: Locale(identifier: "en_US_POSIX"),
                calendar: calendar,
                timeZone: timeZone
            ).month(.abbreviated).day(.defaultDigits)
            return "resets \(Date(timeIntervalSince1970: resetAt).formatted(style))"
        }
        guard let formatted = Self.readableDuration(remaining) else { return nil }
        return "resets in \(formatted)"
    }

    /// The window's length, for the keys whose length is known.
    var length: TimeInterval? {
        switch key {
        case "5h": return 5 * 3_600
        case "weekly": return 7 * 86_400
        case "monthly", "extra_usage":
            guard let resetAt, resetAt.isFinite else { return 30 * 86_400 }
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(secondsFromGMT: 0)!
            let end = Date(timeIntervalSince1970: resetAt)
            guard let start = utc.date(byAdding: .month, value: -1, to: end) else {
                return 30 * 86_400
            }
            let duration = end.timeIntervalSince(start)
            return duration > 0 ? duration : 30 * 86_400
        default: return nil
        }
    }

    /// The percent that even spending would have used by `now` (0...100), which is also
    /// how far through the window `now` is. Nil without a usable future reset time.
    func evenPacePercent(now: Date = Date()) -> Double? {
        guard let resetAt, let length, resetAt.isFinite else { return nil }
        let remaining = resetAt - now.timeIntervalSince1970
        // A reset further away than the window is long is not this window's reset;
        // the slack absorbs clock skew right after a reset.
        guard remaining > 0, remaining <= length * 1.02 else { return nil }
        return max(0, 1 - remaining / length) * 100
    }

    /// Whole percentage points used beyond even pace (negative when under it). The level
    /// and the tooltip both read this, so they cannot disagree at a threshold.
    private func pointsOverPace(now: Date) -> Int? {
        evenPacePercent(now: now).map { Int((Double(usedPercent) - $0).rounded()) }
    }

    /// True when the limit has actually been reached (uses exact spend amounts when present
    /// so near-100% rounding like `$797 / $800` does not falsely report "Limit reached").
    private var isAtLimit: Bool {
        if isSpendLimit, let usedAmount, let limitAmount {
            return usedAmount >= limitAmount
        }
        return usedPercent >= 100
    }

    /// Usage relative to even pace; nil when the pace is unknown.
    func pace(now: Date = Date()) -> PCodeUsagePace? {
        guard let ahead = pointsOverPace(now: now) else { return nil }
        if isAtLimit { return .wellOver }
        guard usedPercent >= PCodeUsagePace.minimumUsed else { return .onTrack }
        if ahead >= PCodeUsagePace.wellOverMargin { return .wellOver }
        if ahead >= PCodeUsagePace.overMargin { return .over }
        return .onTrack
    }

    /// Tooltip for a window's row (e.g. `12 points over even pace`).
    func paceDescription(now: Date = Date()) -> String? {
        guard let ahead = pointsOverPace(now: now) else { return nil }
        if isAtLimit { return "Limit reached" }
        if ahead == 0 { return "On even pace" }
        let points = abs(ahead) == 1 ? "point" : "points"
        return "\(abs(ahead)) \(points) \(ahead > 0 ? "over" : "under") even pace"
    }

    /// Whether the reset time has passed, so `usedPercent` predates the reset.
    func hasReset(now: Date = Date()) -> Bool {
        guard let resetAt, resetAt.isFinite, resetAt > 0 else { return false }
        return resetAt <= now.timeIntervalSince1970
    }

    static func compactDuration(_ seconds: TimeInterval) -> String? {
        guard let parts = durationParts(seconds) else { return nil }
        if parts.days > 0 {
            return parts.hours > 0 ? "\(parts.days)d\(parts.hours)h" : "\(parts.days)d"
        }
        if parts.hours > 0 {
            return parts.minutes > 0 ? "\(parts.hours)h\(parts.minutes)m" : "\(parts.hours)h"
        }
        return "\(max(parts.minutes, 1))m"
    }

    static func readableDuration(_ seconds: TimeInterval) -> String? {
        guard let parts = durationParts(seconds) else { return nil }
        if parts.days > 0 {
            return parts.hours > 0 ? "\(parts.days)d \(parts.hours)h" : "\(parts.days)d"
        }
        if parts.hours > 0 {
            return parts.minutes > 0 ? "\(parts.hours)h \(parts.minutes)m" : "\(parts.hours)h"
        }
        return "\(max(parts.minutes, 1))m"
    }

    private static func durationParts(_ seconds: TimeInterval) -> (days: Int, hours: Int, minutes: Int)? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        let rawMinutes = seconds / 60
        guard rawMinutes < Double(Int.max) else { return nil }
        let totalMinutes = Int(rawMinutes)
        let days = totalMinutes / 1440
        let hours = (totalMinutes % 1440) / 60
        let minutes = totalMinutes % 60
        return (days, hours, minutes)
    }

    private static let zeroDecimalCurrencies: Set<String> = [
        "BIF", "CLP", "DJF", "GNF", "JPY", "KMF", "KRW", "MGA",
        "PYG", "RWF", "UGX", "VND", "VUV", "XAF", "XOF", "XPF",
    ]

    private static let currencySymbols: [String: String] = [
        "USD": "$", "EUR": "€", "GBP": "£", "JPY": "¥",
    ]

    private static func normalizedCurrency(_ raw: String?) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              trimmed.count == 3,
              trimmed.allSatisfy(\.isASCII),
              trimmed.allSatisfy(\.isLetter)
        else { return "USD" }
        return trimmed
    }

    private static func formatDecimal(_ amount: Double, fractionDigits: Int) -> String {
        let rounded = fractionDigits == 0 ? amount.rounded() : amount
        let normalized = rounded == 0 ? 0.0 : rounded
        let style = FloatingPointFormatStyle<Double>(locale: Locale(identifier: "en_US"))
            .precision(.fractionLength(fractionDigits))
            .grouping(.automatic)
        return normalized.formatted(style)
    }

    static func formatMoney(_ amount: Double, currency rawCurrency: String?) -> String {
        let code = normalizedCurrency(rawCurrency)
        let digits = zeroDecimalCurrencies.contains(code) ? 0 : 2
        let number = formatDecimal(amount, fractionDigits: digits)
        if let symbol = currencySymbols[code] {
            return "\(symbol)\(number)"
        }
        return "\(number) \(code)"
    }

    static func formatSpendCompact(
        used: Double,
        limit: Double,
        currency rawCurrency: String?,
        verbose: Bool
    ) -> String {
        let code = normalizedCurrency(rawCurrency)
        let zeroDecimal = zeroDecimalCurrencies.contains(code)
        let usedWhole = abs(used - used.rounded()) < 0.005
        let limitWhole = abs(limit - limit.rounded()) < 0.005
        let usedDigits: Int
        if zeroDecimal || usedWhole {
            usedDigits = 0
        } else if verbose {
            usedDigits = used < 100 ? 2 : 0
        } else {
            usedDigits = used < 1 ? 2 : 0
        }
        let limitDigits = (zeroDecimal || limitWhole || limit >= 100) ? 0 : 2
        let usedNum = formatDecimal(used, fractionDigits: usedDigits)
        let limitNum = formatDecimal(limit, fractionDigits: limitDigits)
        if let symbol = currencySymbols[code] {
            return "\(symbol)\(usedNum)/\(symbol)\(limitNum)"
        }
        return "\(usedNum)/\(limitNum) \(code)"
    }
}

/// A model-family quota group (used by Antigravity: Gemini vs. Claude/GPT).
struct PCodeUsageGroup: Equatable, Codable, Identifiable {
    let name: String
    let windows: [PCodeUsageWindow]

    var id: String { name }
}

/// Decoded payload from `pcode --usage-json <provider>`.
struct PCodeProviderUsage: Equatable, Codable {
    let provider: String
    let windows: [PCodeUsageWindow]
    let groups: [PCodeUsageGroup]?
    let email: String?

    init(
        provider: String,
        windows: [PCodeUsageWindow],
        groups: [PCodeUsageGroup]? = nil,
        email: String? = nil
    ) {
        self.provider = provider
        self.windows = windows
        self.groups = groups
        self.email = email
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
    func windows(forModel model: String) -> [PCodeUsageWindow] {
        if provider == "antigravity", let groups, !groups.isEmpty {
            let modelName = PCodeSessionMetadataDisplay.splitModel(model).name.lowercased()
            if modelName.contains("claude") || modelName.contains("gpt") {
                if let match = groups.first(where: {
                    let name = $0.name.lowercased()
                    return name.contains("claude") || name.contains("gpt")
                }), !match.windows.isEmpty {
                    return match.windows
                }
            } else if modelName.contains("gemini") {
                if let match = groups.first(where: { $0.name.lowercased().contains("gemini") }),
                   !match.windows.isEmpty {
                    return match.windows
                }
            }
            if let first = groups.first(where: { !$0.windows.isEmpty }) {
                return first.windows
            }
        }
        return windows
    }

    /// Windows to render in the compact titlebar pill: omits `extra_usage` overage rows
    /// when primary rate-limit windows are already shown, while keeping enterprise
    /// `monthly` spend limits when they are the sole limit.
    func titleBarWindows(forModel model: String) -> [PCodeUsageWindow] {
        let all = windows(forModel: model)
        let primary = all.filter { $0.key != "extra_usage" }
        return primary.isEmpty ? all : primary
    }
}

/// All-time estimated standard API credit value across subscription providers for one profile.
struct PCodeUsageTotal: Equatable, Codable, Sendable {
    let apiEquivalentUSD: Double
    let apiEquivalentPartial: Bool?
    let since: Double?
    let byProvider: [String: Double]?

    init(
        apiEquivalentUSD: Double,
        apiEquivalentPartial: Bool? = nil,
        since: Double? = nil,
        byProvider: [String: Double]? = nil
    ) {
        self.apiEquivalentUSD = apiEquivalentUSD
        self.apiEquivalentPartial = apiEquivalentPartial
        self.since = since
        self.byProvider = byProvider
    }

    private enum CodingKeys: String, CodingKey {
        case apiEquivalentUSD = "api_equivalent_usd"
        case apiEquivalentPartial = "api_equivalent_partial"
        case since
        case byProvider = "by_provider"
    }

    var hasCost: Bool {
        apiEquivalentUSD.isFinite && apiEquivalentUSD > 0
    }

    /// Headline amount shown on the right of the usage card footer (e.g. `~$1,622.69`, `~$1,622.69+`, `<$0.01`).
    var formattedAmount: String? {
        guard hasCost else { return nil }
        let suffix = (apiEquivalentPartial == true) ? "+" : ""
        if apiEquivalentUSD < 0.01 {
            return "<$0.01\(suffix)"
        }
        return "~\(PCodeUsageWindow.formatMoney(apiEquivalentUSD, currency: "USD"))\(suffix)"
    }

    /// Compact per-provider summary when 2+ providers contributed (e.g. `Claude ~$902 · AGY ~$557`).
    var providerBreakdownDescription: String? {
        guard let byProvider else { return nil }
        let parts: [String] = PCodeUsageStore.orderedProviders.compactMap { provider in
            guard let amount = byProvider[provider], amount.isFinite, amount > 0 else { return nil }
            return "\(PCodeUsageStore.shortName(for: provider)) \(Self.formatCompactUSD(amount))"
        }
        return parts.count >= 2 ? parts.joined(separator: " · ") : nil
    }

    /// Human-readable start date of recorded usage (e.g. `Sep 15, 2026`).
    func sinceDescription(timeZone: TimeZone = .current) -> String? {
        guard let since, since.isFinite, since > 0 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let style = Date.FormatStyle(
            locale: Locale(identifier: "en_US_POSIX"),
            calendar: calendar,
            timeZone: timeZone
        ).month(.abbreviated).day(.defaultDigits).year(.defaultDigits)
        return Date(timeIntervalSince1970: since).formatted(style)
    }

    /// Subtitle shown below the footer headline: provider breakdown when multiple providers
    /// contributed, otherwise `Since <date>`.
    func subtitle(timeZone: TimeZone = .current) -> String? {
        if let breakdown = providerBreakdownDescription {
            return breakdown
        }
        if let dateText = sinceDescription(timeZone: timeZone) {
            return "Since \(dateText)"
        }
        return nil
    }

    /// Hover tooltip with provenance, start date, and exact per-provider amounts.
    func tooltip(timeZone: TimeZone = .current) -> String {
        var base = "Estimated standard API cost for all pcode subscription usage"
        if let dateText = sinceDescription(timeZone: timeZone) {
            base += " since \(dateText)"
        }
        if apiEquivalentPartial == true {
            base += " (some models unpriced)"
        }
        if let byProvider {
            let detailParts: [String] = PCodeUsageStore.orderedProviders.compactMap { provider in
                guard let amount = byProvider[provider], amount.isFinite, amount > 0 else { return nil }
                let formatted = amount < 0.01
                    ? "<$0.01"
                    : "~\(PCodeUsageWindow.formatMoney(amount, currency: "USD"))"
                return "\(PCodeUsageStore.displayName(for: provider)) \(formatted)"
            }
            if !detailParts.isEmpty {
                base += " · " + detailParts.joined(separator: " · ")
            }
        }
        return base
    }

    private static func formatCompactUSD(_ amount: Double) -> String {
        if amount < 0.01 { return "<$0.01" }
        if amount >= 100 {
            let style = FloatingPointFormatStyle<Double>(locale: Locale(identifier: "en_US"))
                .precision(.fractionLength(0))
                .grouping(.automatic)
            return "~$\(amount.rounded().formatted(style))"
        }
        return "~\(PCodeUsageWindow.formatMoney(amount, currency: "USD"))"
    }
}

/// App-wide cache of subscription quota percentages (`claude`, `openai-codex`, `antigravity`)
/// for the native window titlebar and usage popover.
///
/// One fetch per provider serves every pane using that provider, with disk caching for
/// instant startup, recent-provider tracking for multi-provider titlebar pills, and TTL /
/// failure backoff so multiple panes or logged-out providers never stampede.
@MainActor
final class PCodeUsageStore: ObservableObject {
    enum FetchResult: Sendable {
        case success(PCodeProviderUsage)
        case failure(String?, email: String? = nil)
    }

    private struct PersistedCache: Codable {
        var usageByProvider: [String: PCodeProviderUsage]
        var emailByProvider: [String: String]?
        var lastUpdatedByProvider: [String: Date]
        var lastUsedByProvider: [String: Date]
        var lastModelByProvider: [String: String]
        var hiddenProviders: Set<String>?
        var totalUsage: PCodeUsageTotal?
    }

    @Published private(set) var usageByProvider: [String: PCodeProviderUsage]
    @Published private(set) var emailByProvider: [String: String]
    @Published private(set) var loadingProviders: Set<String> = []
    @Published private(set) var errorByProvider: [String: String] = [:]
    @Published private(set) var lastUpdatedByProvider: [String: Date]
    @Published private(set) var lastUsedByProvider: [String: Date]
    @Published private(set) var hiddenProviders: Set<String>
    @Published private(set) var totalUsage: PCodeUsageTotal?
    @Published private(set) var isLoadingTotal: Bool = false

    nonisolated static let orderedProviders: [String] = ["claude", "openai-codex", "antigravity"]
    static let supportedProviders: Set<String> = Set(orderedProviders)
    static let defaultRecentWindowDays: Int = 14
    static let defaultCacheKey = "PCodeUsageStoreCache"

    private struct ProfileBucket {
        var usageByProvider: [String: PCodeProviderUsage] = [:]
        var emailByProvider: [String: String] = [:]
        var lastUpdatedByProvider: [String: Date] = [:]
        var errorByProvider: [String: String] = [:]
        var lastAttempt: [String: Date] = [:]
        var totalUsage: PCodeUsageTotal?
        var lastTotalUpdated: Date?
        var lastTotalAttempt: Date?
    }

    @Published private(set) var activeProfileID: UUID = PCodeProfile.defaultID
    private var bucketsByProfile: [UUID: ProfileBucket] = [:]
    private var loadingKeys: Set<String> = []
    private var loadingTotalProfiles: Set<UUID> = []

    private var lastModelByProvider: [String: String]
    private var lastAttempt: [String: Date] = [:]
    private var lastTotalUpdated: Date?
    private var lastTotalAttempt: Date?
    private let ttl: TimeInterval
    private let turnRefreshCooldown: TimeInterval
    private let failureBackoff: TimeInterval
    private let totalCooldown: TimeInterval = 15
    private let recentWindowSeconds: TimeInterval
    private let cacheDefaults: UserDefaults?
    private let cacheKey: String
    private let profileResolver: @MainActor (String) -> UUID
    private let fetcher: (String, String, UUID, @escaping @Sendable (FetchResult) -> Void) -> Void
    private let totalFetcher: ((String, UUID, @escaping @Sendable (PCodeUsageTotal?) -> Void) -> Void)?

    nonisolated init(
        ttl: TimeInterval = 180,
        turnRefreshCooldown: TimeInterval = 60,
        failureBackoff: TimeInterval = 120,
        recentWindowDays: Int = PCodeUsageStore.defaultRecentWindowDays,
        cacheDefaults: UserDefaults? = .standard,
        cacheKey: String = PCodeUsageStore.defaultCacheKey,
        profileResolver: (@MainActor (String) -> UUID)? = nil,
        totalFetcher: ((String, UUID, @escaping @Sendable (PCodeUsageTotal?) -> Void) -> Void)? = nil,
        fetcher: ((String, String, @escaping @Sendable (FetchResult) -> Void) -> Void)? = nil
    ) {
        self.ttl = ttl
        self.turnRefreshCooldown = turnRefreshCooldown
        self.failureBackoff = failureBackoff
        self.recentWindowSeconds = TimeInterval(max(1, recentWindowDays)) * 86_400
        self.cacheDefaults = cacheDefaults
        self.cacheKey = cacheKey
        self.profileResolver = profileResolver ?? { PCodeProfileStore.shared.profile(forProject: $0).id }
        if let fetcher {
            self.fetcher = { provider, directory, _, completion in
                fetcher(provider, directory, completion)
            }
            self.totalFetcher = totalFetcher
        } else {
            self.fetcher = Self.fetchFromCLI
            self.totalFetcher = totalFetcher ?? Self.fetchTotalFromCLI
        }
        let decoded = Self.loadPersistedCache(defaults: cacheDefaults, key: cacheKey)
        let initialUsage = decoded?.usageByProvider.filter { Self.supportedProviders.contains($0.key) } ?? [:]
        var initialEmails = (decoded?.emailByProvider ?? [:])
            .filter { Self.supportedProviders.contains($0.key) }
            .compactMapValues { PCodeProviderUsage.normalizedEmail($0) }
        for (provider, usage) in initialUsage {
            if initialEmails[provider] == nil, let email = usage.displayEmail {
                initialEmails[provider] = email
            }
        }
        self._usageByProvider = Published(initialValue: initialUsage)
        self._emailByProvider = Published(initialValue: initialEmails)
        self._lastUpdatedByProvider = Published(initialValue: decoded?.lastUpdatedByProvider.filter { Self.supportedProviders.contains($0.key) } ?? [:])
        self._lastUsedByProvider = Published(initialValue: decoded?.lastUsedByProvider.filter { Self.supportedProviders.contains($0.key) } ?? [:])
        self.lastModelByProvider = decoded?.lastModelByProvider.filter { Self.supportedProviders.contains($0.key) } ?? [:]
        self._hiddenProviders = Published(initialValue: (decoded?.hiddenProviders ?? []).filter { Self.supportedProviders.contains($0) })
        self._totalUsage = Published(initialValue: decoded?.totalUsage)
    }

    static func provider(forModel model: String) -> String? {
        guard let provider = PCodeSessionMetadataDisplay.splitModel(model).provider,
              supportedProviders.contains(provider)
        else { return nil }
        return provider
    }

    nonisolated static func displayName(for provider: String) -> String {
        switch provider {
        case "claude": return "Claude Code"
        case "openai-codex": return "Codex"
        case "antigravity": return "Antigravity"
        default: return provider
        }
    }

    nonisolated static func shortName(for provider: String) -> String {
        switch provider {
        case "claude": return "Claude"
        case "openai-codex": return "Codex"
        case "antigravity": return "AGY"
        default: return provider
        }
    }

    /// Record that the user has a session on `model` so its provider is automatically
    /// included in the multi-provider titlebar pill for `recentWindowDays`.
    func recordUsage(forModel model: String, now: Date = Date()) {
        guard let provider = Self.provider(forModel: model) else { return }
        let previousUsed = lastUsedByProvider[provider]
        let previousModel = lastModelByProvider[provider]
        let usedChanged = previousUsed.map { abs(now.timeIntervalSince($0)) >= 60 } ?? true
        let modelChanged = previousModel != model
        guard usedChanged || modelChanged else { return }
        lastUsedByProvider[provider] = now
        lastModelByProvider[provider] = model
        saveCache()
    }

    func isHidden(_ provider: String) -> Bool {
        hiddenProviders.contains(provider)
    }

    func toggleHidden(_ provider: String) {
        guard Self.supportedProviders.contains(provider) else { return }
        if hiddenProviders.contains(provider) {
            hiddenProviders.remove(provider)
        } else {
            hiddenProviders.insert(provider)
        }
        saveCache()
    }

    /// True when a CLI usage error indicates the provider is logged out rather than
    /// a transient network/timeout error.
    static func isLoggedOutError(_ message: String?) -> Bool {
        guard let raw = message?.lowercased(), !raw.isEmpty else { return false }
        if raw.contains("not logged in")
            || raw.contains("/login")
            || raw.contains("log in")
            || raw.contains("unauthorized")
            || raw.contains("http 401")
            || raw.contains("authentication required")
        {
            return true
        }
        if raw.contains("no ") && raw.contains(" login") && !raw.contains("for this login") {
            return true
        }
        return false
    }

    /// Providers to display in the titlebar, in canonical order: the active pane's provider
    /// (if supported and not hidden) plus any other non-hidden provider used within
    /// `recentWindowSeconds`. The order never depends on which pane is active, so pills
    /// stay in a fixed position as the user switches sessions.
    func recentProviders(activeModel: String, now: Date = Date()) -> [String] {
        let activeProvider = Self.provider(forModel: activeModel)
        return Self.orderedProviders.filter { provider in
            guard !hiddenProviders.contains(provider) else { return false }
            if provider == activeProvider { return true }
            guard let lastUsed = lastUsedByProvider[provider] else { return false }
            return now.timeIntervalSince(lastUsed) <= recentWindowSeconds
        }
    }

    /// Providers to display in the usage popover in canonical order, with any hidden
    /// providers moved to the bottom (preserving canonical order within each group).
    var popoverProviders: [String] {
        let visible = Self.orderedProviders.filter { !hiddenProviders.contains($0) }
        let hidden = Self.orderedProviders.filter { hiddenProviders.contains($0) }
        return visible + hidden
    }

    func windows(forModel model: String) -> [PCodeUsageWindow] {
        guard let provider = Self.provider(forModel: model) else { return [] }
        return windows(forProvider: provider, activeModel: model)
    }

    func windows(forProvider provider: String, activeModel: String? = nil) -> [PCodeUsageWindow] {
        guard let usage = usageByProvider[provider] else { return [] }
        if let activeModel, Self.provider(forModel: activeModel) == provider {
            return usage.windows(forModel: activeModel)
        }
        return usage.windows(forModel: lastModelByProvider[provider] ?? "")
    }

    func titleBarWindows(forProvider provider: String, activeModel: String? = nil) -> [PCodeUsageWindow] {
        guard let usage = usageByProvider[provider] else { return [] }
        if let activeModel, Self.provider(forModel: activeModel) == provider {
            return usage.titleBarWindows(forModel: activeModel)
        }
        return usage.titleBarWindows(forModel: lastModelByProvider[provider] ?? "")
    }

    func email(forProvider provider: String) -> String? {
        PCodeProviderUsage.normalizedEmail(emailByProvider[provider]) ?? usageByProvider[provider]?.displayEmail
    }

    func isStale(provider: String, now: Date = Date()) -> Bool {
        guard let updated = lastUpdatedByProvider[provider] else { return true }
        return now.timeIntervalSince(updated) >= ttl
    }

    var latestUpdate: Date? {
        lastUpdatedByProvider.values.max()
    }

    var isRefreshingAny: Bool {
        !loadingProviders.isEmpty || isLoadingTotal
    }

    /// Switch the displayed usage state to the profile for `directory` if it changed.
    func switchProfileIfNeeded(forDirectory directory: String) {
        let targetID = profileResolver(directory)
        guard targetID != activeProfileID else { return }
        bucketsByProfile[activeProfileID] = ProfileBucket(
            usageByProvider: usageByProvider,
            emailByProvider: emailByProvider,
            lastUpdatedByProvider: lastUpdatedByProvider,
            errorByProvider: errorByProvider,
            lastAttempt: lastAttempt,
            totalUsage: totalUsage,
            lastTotalUpdated: lastTotalUpdated,
            lastTotalAttempt: lastTotalAttempt
        )
        activeProfileID = targetID
        let bucket = bucketsByProfile[targetID] ?? ProfileBucket()
        usageByProvider = bucket.usageByProvider
        emailByProvider = bucket.emailByProvider
        lastUpdatedByProvider = bucket.lastUpdatedByProvider
        errorByProvider = bucket.errorByProvider
        lastAttempt = bucket.lastAttempt
        totalUsage = bucket.totalUsage
        lastTotalUpdated = bucket.lastTotalUpdated
        lastTotalAttempt = bucket.lastTotalAttempt
        loadingProviders = Set(
            Self.orderedProviders.filter { loadingKeys.contains("\(targetID.uuidString):\($0)") }
        )
        isLoadingTotal = loadingTotalProfiles.contains(targetID)
    }

    /// Refresh the active model's provider in the background when the cache is missing or stale.
    func refreshIfNeeded(
        forModel model: String,
        directory: String,
        afterTurn: Bool = false,
        now: Date = Date()
    ) {
        switchProfileIfNeeded(forDirectory: directory)
        recordUsage(forModel: model, now: now)
        guard let provider = Self.provider(forModel: model) else { return }
        refreshProvider(provider, directory: directory, afterTurn: afterTurn, force: false, now: now)
        if afterTurn || totalUsage == nil {
            refreshTotal(directory: directory, force: false, now: now)
        }
    }

    /// Refresh the active provider and all recently-used providers when missing or stale.
    func refreshRecentIfNeeded(
        activeModel: String,
        directory: String,
        afterTurn: Bool = false,
        now: Date = Date()
    ) {
        switchProfileIfNeeded(forDirectory: directory)
        recordUsage(forModel: activeModel, now: now)
        let activeProvider = Self.provider(forModel: activeModel)
        for provider in recentProviders(activeModel: activeModel, now: now) {
            refreshProvider(
                provider,
                directory: directory,
                afterTurn: afterTurn && provider == activeProvider,
                force: false,
                now: now)
        }
        if afterTurn || totalUsage == nil {
            refreshTotal(directory: directory, force: false, now: now)
        }
    }

    /// Refresh all supported providers and the local all-time API total (used when opening the popover or clicking Refresh).
    func refreshAll(directory: String, force: Bool = false, now: Date = Date()) {
        switchProfileIfNeeded(forDirectory: directory)
        for provider in Self.orderedProviders {
            refreshProvider(provider, directory: directory, afterTurn: false, force: force, now: now)
        }
        refreshTotal(directory: directory, force: force, now: now)
    }

    private func refreshTotal(directory: String, force: Bool, now: Date) {
        guard let totalFetcher else { return }
        let requestProfileID = activeProfileID
        guard !loadingTotalProfiles.contains(requestProfileID) else { return }
        if !force {
            if let attempt = lastTotalAttempt,
               lastTotalUpdated.map({ attempt > $0 }) ?? true {
                if now.timeIntervalSince(attempt) < failureBackoff { return }
            } else if let success = lastTotalUpdated {
                if now.timeIntervalSince(success) < totalCooldown { return }
            }
        }

        loadingTotalProfiles.insert(requestProfileID)
        isLoadingTotal = true
        lastTotalAttempt = now
        totalFetcher(directory, requestProfileID) { [weak self] fetched in
            let apply: @MainActor () -> Void = {
                guard let self else { return }
                self.loadingTotalProfiles.remove(requestProfileID)
                let isCurrent = self.activeProfileID == requestProfileID
                if isCurrent {
                    self.isLoadingTotal = false
                }
                guard let fetched else { return }
                if isCurrent {
                    self.totalUsage = fetched
                    self.lastTotalUpdated = now
                    if requestProfileID == PCodeProfile.defaultID {
                        self.saveCache()
                    }
                } else {
                    var bucket = self.bucketsByProfile[requestProfileID] ?? ProfileBucket()
                    bucket.totalUsage = fetched
                    bucket.lastTotalUpdated = now
                    self.bucketsByProfile[requestProfileID] = bucket
                    if requestProfileID == PCodeProfile.defaultID {
                        self.saveCache()
                    }
                }
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(apply)
            } else {
                Task { @MainActor in apply() }
            }
        }
    }

    private func refreshProvider(
        _ provider: String,
        directory: String,
        afterTurn: Bool,
        force: Bool,
        now: Date
    ) {
        guard Self.supportedProviders.contains(provider) else { return }
        let requestProfileID = activeProfileID
        let loadKey = "\(requestProfileID.uuidString):\(provider)"
        guard !loadingKeys.contains(loadKey) else { return }
        if !force {
            if let attempt = lastAttempt[provider],
               lastUpdatedByProvider[provider].map({ attempt > $0 }) ?? true {
                if now.timeIntervalSince(attempt) < failureBackoff { return }
            } else if let success = lastUpdatedByProvider[provider] {
                let minAge = afterTurn ? turnRefreshCooldown : ttl
                if now.timeIntervalSince(success) < minAge { return }
            }
        }

        loadingKeys.insert(loadKey)
        loadingProviders.insert(provider)
        lastAttempt[provider] = now
        fetcher(provider, directory, requestProfileID) { [weak self] result in
            let apply: @MainActor () -> Void = {
                guard let self else { return }
                self.loadingKeys.remove(loadKey)
                let isCurrent = self.activeProfileID == requestProfileID
                if isCurrent {
                    self.loadingProviders.remove(provider)
                }
                switch result {
                case .success(let usage):
                    let email = usage.displayEmail
                    if usage.hasLimits {
                        if isCurrent {
                            self.usageByProvider[provider] = usage
                            self.emailByProvider[provider] = email
                            self.lastUpdatedByProvider[provider] = now
                            self.errorByProvider.removeValue(forKey: provider)
                            if requestProfileID == PCodeProfile.defaultID {
                                self.saveCache()
                            }
                        } else {
                            var bucket = self.bucketsByProfile[requestProfileID] ?? ProfileBucket()
                            bucket.usageByProvider[provider] = usage
                            bucket.emailByProvider[provider] = email
                            bucket.lastUpdatedByProvider[provider] = now
                            bucket.errorByProvider.removeValue(forKey: provider)
                            self.bucketsByProfile[requestProfileID] = bucket
                            if requestProfileID == PCodeProfile.defaultID {
                                self.saveCache()
                            }
                        }
                    } else {
                        let noLimitsMessage = email != nil
                            ? "No limits reported for this login."
                            : "No \(Self.displayName(for: provider)) subscription login."
                        if isCurrent {
                            self.emailByProvider[provider] = email
                            self.evictProvider(provider, ifUsedAtOrBefore: now)
                            self.errorByProvider[provider] = noLimitsMessage
                        } else {
                            var bucket = self.bucketsByProfile[requestProfileID] ?? ProfileBucket()
                            bucket.usageByProvider.removeValue(forKey: provider)
                            bucket.lastUpdatedByProvider.removeValue(forKey: provider)
                            bucket.emailByProvider[provider] = email
                            bucket.errorByProvider[provider] = noLimitsMessage
                            self.bucketsByProfile[requestProfileID] = bucket
                            if requestProfileID == PCodeProfile.defaultID {
                                self.saveCache()
                            }
                        }
                    }
                case .failure(let message, let rawEmail):
                    let loggedOut = Self.isLoggedOutError(message)
                    let email = PCodeProviderUsage.normalizedEmail(rawEmail)
                    if isCurrent {
                        let accountChanged: Bool = {
                            guard let email,
                                  let existing = self.usageByProvider[provider]?.displayEmail
                            else { return false }
                            return existing.caseInsensitiveCompare(email) != .orderedSame
                        }()
                        if loggedOut || accountChanged {
                            if let email {
                                self.emailByProvider[provider] = email
                            } else if loggedOut {
                                self.emailByProvider.removeValue(forKey: provider)
                            }
                            self.evictProvider(provider, ifUsedAtOrBefore: now)
                        } else if let email {
                            self.emailByProvider[provider] = email
                            if requestProfileID == PCodeProfile.defaultID {
                                self.saveCache()
                            }
                        }
                        if let message, !message.isEmpty {
                            self.errorByProvider[provider] = message
                        } else if self.usageByProvider[provider] == nil {
                            self.errorByProvider[provider] = "Unavailable"
                        }
                    } else {
                        var bucket = self.bucketsByProfile[requestProfileID] ?? ProfileBucket()
                        let accountChanged: Bool = {
                            guard let email,
                                  let existing = bucket.usageByProvider[provider]?.displayEmail
                            else { return false }
                            return existing.caseInsensitiveCompare(email) != .orderedSame
                        }()
                        if loggedOut || accountChanged {
                            bucket.usageByProvider.removeValue(forKey: provider)
                            bucket.lastUpdatedByProvider.removeValue(forKey: provider)
                            if let email {
                                bucket.emailByProvider[provider] = email
                            } else if loggedOut {
                                bucket.emailByProvider.removeValue(forKey: provider)
                            }
                        } else if let email {
                            bucket.emailByProvider[provider] = email
                        }
                        if let message, !message.isEmpty {
                            bucket.errorByProvider[provider] = message
                        } else if bucket.usageByProvider[provider] == nil {
                            bucket.errorByProvider[provider] = "Unavailable"
                        }
                        self.bucketsByProfile[requestProfileID] = bucket
                        if (loggedOut || accountChanged || email != nil) && requestProfileID == PCodeProfile.defaultID {
                            self.saveCache()
                        }
                    }
                }
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(apply)
            } else {
                Task { @MainActor in apply() }
            }
        }
    }

    private func evictProvider(_ provider: String, ifUsedAtOrBefore cutoff: Date) {
        usageByProvider.removeValue(forKey: provider)
        lastUpdatedByProvider.removeValue(forKey: provider)
        if lastUsedByProvider[provider].map({ $0 <= cutoff }) ?? true {
            lastUsedByProvider.removeValue(forKey: provider)
            lastModelByProvider.removeValue(forKey: provider)
        }
        saveCache()
    }

    // MARK: - Persistence

    nonisolated private static func loadPersistedCache(defaults: UserDefaults?, key: String) -> PersistedCache? {
        guard let defaults,
              let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(PersistedCache.self, from: data)
        else { return nil }
        return decoded
    }

    private func saveCache() {
        guard let defaults = cacheDefaults else { return }
        let defaultUsage: [String: PCodeProviderUsage]
        let defaultEmails: [String: String]
        let defaultUpdated: [String: Date]
        let defaultTotal: PCodeUsageTotal?
        if activeProfileID == PCodeProfile.defaultID {
            defaultUsage = usageByProvider
            defaultEmails = emailByProvider
            defaultUpdated = lastUpdatedByProvider
            defaultTotal = totalUsage
        } else {
            let bucket = bucketsByProfile[PCodeProfile.defaultID]
            defaultUsage = bucket?.usageByProvider ?? [:]
            defaultEmails = bucket?.emailByProvider ?? [:]
            defaultUpdated = bucket?.lastUpdatedByProvider ?? [:]
            defaultTotal = bucket?.totalUsage
        }
        let payload = PersistedCache(
            usageByProvider: defaultUsage,
            emailByProvider: defaultEmails,
            lastUpdatedByProvider: defaultUpdated,
            lastUsedByProvider: lastUsedByProvider,
            lastModelByProvider: lastModelByProvider,
            hiddenProviders: hiddenProviders,
            totalUsage: defaultTotal)
        if let data = try? JSONEncoder().encode(payload) {
            defaults.set(data, forKey: cacheKey)
        }
    }

    // MARK: - CLI Fetcher

    private struct CLIProcessResult: Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
        let spawnFailed: Bool
    }

    nonisolated private static func runUsageJSONProcess(
        args: [String],
        directory: String,
        timeoutSeconds: TimeInterval = 35.0,
        completion: @escaping @Sendable (CLIProcessResult) -> Void
    ) {
        DispatchQueue.global(qos: .utility).async {
            var isDir: ObjCBool = false
            let dir = (FileManager.default.fileExists(atPath: directory, isDirectory: &isDir) && isDir.boolValue)
                ? directory
                : NSHomeDirectory()
            PCodeWorkspaceMode.awaitLoginShellCache(timeout: 2.0)
            let launch = PCodeWorkspaceMode.launchConfig(args, directory: dir)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", "exec \(launch.command)"]
            proc.currentDirectoryURL = URL(fileURLWithPath: dir)
            var env = ProcessInfo.processInfo.environment.filter { key, _ in
                !PCodeProfileStore.credentialEnvKeys.contains(key)
            }
            env.merge(launch.env) { _, new in new }
            proc.environment = env
            let stdout = Pipe()
            let stderr = Pipe()
            proc.standardOutput = stdout
            proc.standardError = stderr
            proc.standardInput = FileHandle.nullDevice

            let lock = NSLock()
            var finished = false
            let finish: @Sendable (CLIProcessResult) -> Void = { result in
                lock.lock()
                let first = !finished
                finished = true
                lock.unlock()
                if first { completion(result) }
            }

            let timeout = DispatchWorkItem {
                let pid = proc.processIdentifier
                if proc.isRunning {
                    proc.terminate()
                    if pid > 0 {
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
                            if proc.isRunning { _ = kill(pid, SIGKILL) }
                        }
                    }
                }
                finish(CLIProcessResult(exitCode: -1, stdout: Data(), stderr: Data(), timedOut: true, spawnFailed: false))
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)
            defer { timeout.cancel() }

            do {
                try proc.run()
            } catch {
                finish(CLIProcessResult(exitCode: -1, stdout: Data(), stderr: Data(), timedOut: false, spawnFailed: true))
                return
            }

            let stderrBox = LockBox<Data>(Data())
            let stderrGroup = DispatchGroup()
            stderrGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                stderrBox.set((try? stderr.fileHandleForReading.readToEnd()) ?? Data())
                stderrGroup.leave()
            }

            let data = (try? stdout.fileHandleForReading.readToEnd()) ?? Data()
            stderrGroup.wait()
            proc.waitUntilExit()

            finish(CLIProcessResult(
                exitCode: proc.terminationStatus,
                stdout: data,
                stderr: stderrBox.get(),
                timedOut: false,
                spawnFailed: false))
        }
    }

    nonisolated private static func fetchFromCLI(
        provider: String,
        directory: String,
        profileID: UUID,
        completion: @escaping @Sendable (FetchResult) -> Void
    ) {
        runUsageJSONProcess(
            args: ["--usage-json", provider, "--profile", profileID.uuidString],
            directory: directory
        ) { result in
            if result.timedOut {
                completion(.failure("Timed out"))
                return
            }
            if result.spawnFailed {
                completion(.failure("Could not run pcode"))
                return
            }
            if result.exitCode == 0,
               let decoded = try? JSONDecoder().decode(PCodeProviderUsage.self, from: result.stdout) {
                completion(.success(decoded))
                return
            }
            let errText = String(data: result.stderr, encoding: .utf8)?
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first(where: { !$0.isEmpty })
            let failureEmail = (try? JSONDecoder().decode(PCodeProviderUsage.self, from: result.stdout))?.displayEmail
            completion(.failure(errText, email: failureEmail))
        }
    }

    nonisolated private static func fetchTotalFromCLI(
        directory: String,
        profileID: UUID,
        completion: @escaping @Sendable (PCodeUsageTotal?) -> Void
    ) {
        runUsageJSONProcess(
            args: ["--usage-json", "total", "--profile", profileID.uuidString],
            directory: directory,
            timeoutSeconds: 60.0
        ) { result in
            guard !result.timedOut,
                  !result.spawnFailed,
                  result.exitCode == 0,
                  let decoded = try? JSONDecoder().decode(PCodeUsageTotal.self, from: result.stdout)
            else {
                completion(nil)
                return
            }
            completion(decoded)
        }
    }
}

private final class LockBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func set(_ newValue: Value) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> Value { lock.lock(); defer { lock.unlock() }; return value }
}
