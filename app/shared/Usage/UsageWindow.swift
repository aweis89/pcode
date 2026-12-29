import Foundation

/// How a quota window's usage compares with spending it evenly until the reset.
enum UsagePace: Equatable {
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
struct UsageWindow: Equatable, Codable, Identifiable {
    let key: String
    let label: String
    let usedPercent: Int
    let resetAt: Double?
    let usedAmount: Double?
    let limitAmount: Double?
    let currency: String?
    /// The last synced percentage when `usedPercent` is projected from local spend since then.
    /// Never encoded: estimates are recomputed from the ledger, not persisted.
    var syncedPercent: Int? = nil

    var id: String { key }

    var isEstimated: Bool { syncedPercent != nil }

    /// This window with `usedPercent` projected to `percent`.
    func estimated(percent: Int) -> UsageWindow {
        var copy = UsageWindow(
            key: key,
            label: label,
            usedPercent: percent,
            resetAt: resetAt,
            usedAmount: usedAmount,
            limitAmount: limitAmount,
            currency: currency)
        copy.syncedPercent = syncedPercent ?? usedPercent
        return copy
    }

    init(
        key: String,
        label: String,
        usedPercent: Int,
        resetAt: Double? = nil,
        usedAmount: Double? = nil,
        limitAmount: Double? = nil,
        currency: String? = nil
    ) {
        self.key = key
        self.label = label
        self.usedPercent = usedPercent
        self.resetAt = resetAt
        self.usedAmount = usedAmount
        self.limitAmount = limitAmount
        self.currency = currency
    }

    private enum CodingKeys: String, CodingKey {
        case key
        case label
        case usedPercent = "used_percent"
        case resetAt = "reset_at"
        case usedAmount = "used_amount"
        case limitAmount = "limit_amount"
        case currency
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

    /// Compact window label. For the weekly window, replaces the static `wk`
    /// with the compact time remaining until reset (e.g. `6d5h`) when `resetAt` is in the future.
    func displayLabel(now: Date = Date()) -> String {
        countdownLabel(now: now) ?? label
    }

    /// Short name before the value in a Plan Usage meter row.
    var meterLabel: String {
        switch key {
        case "5h": return "5h"
        case "weekly": return "Wk"
        case "monthly": return "Mo"
        case "extra_usage": return "Extra"
        default: return label
        }
    }

    /// Time until reset at the end of a meter row (`3d12h`, `21h`, `2h14m`). Long spans
    /// drop their smallest unit so the row keeps it at the panel's width; the tooltip
    /// has the exact time.
    func meterTimeLeft(now: Date) -> String? {
        guard let resetAt, let parts = Self.durationParts(resetAt - now.timeIntervalSince1970) else {
            return nil
        }
        if parts.days >= 10 || (parts.days > 0 && parts.hours == 0) { return "\(parts.days)d" }
        if parts.days > 0 { return "\(parts.days)d\(parts.hours)h" }
        if parts.hours >= 10 || (parts.hours > 0 && parts.minutes == 0) { return "\(parts.hours)h" }
        if parts.hours > 0 { return "\(parts.hours)h\(parts.minutes)m" }
        return "\(max(parts.minutes, 1))m"
    }

    /// Everything the slim meter row leaves out, one fact per line, for its tooltip.
    /// Stale data drops the budget and forecast, which would mislead.
    func meterTooltip(now: Date, stale: Bool = false) -> String {
        let used = spendDescription ?? "\(isEstimated ? "~" : "")\(usedPercent)% used"
        var lines = ["\(popoverLabel): \(used)"]
        let reset = resetDescription(now: now).map { $0.prefix(1).uppercased() + $0.dropFirst() }
        lines += [reset, paceDescription(now: now)].compactMap { $0 }
        if !stale {
            lines += [budgetDescription(now: now), forecastDescription(now: now)].compactMap { $0 }
        }
        if let syncedPercent {
            lines.append("Estimated from pcode usage since the last sync (\(syncedPercent)%)")
        }
        if stale { lines.append("Stale usage") }
        return lines.joined(separator: "\n")
    }

    /// Primary value in a meter row (`$5.23/$800` / `$5/$800` for spend limits, else `N%` or `~N%`).
    func titleBarValue(verbose: Bool) -> String {
        guard isSpendLimit, let usedAmount, let limitAmount else {
            return isEstimated ? "~\(usedPercent)%" : "\(usedPercent)%"
        }
        return Self.formatSpendCompact(
            used: usedAmount,
            limit: limitAmount,
            currency: currency,
            verbose: verbose)
    }

    /// Exact spend for a meter row's tooltip (e.g. `$5.23 of $800.00`).
    var spendDescription: String? {
        guard isSpendLimit, let usedAmount, let limitAmount else { return nil }
        let usedText = Self.formatMoney(usedAmount, currency: currency)
        let limitText = Self.formatMoney(limitAmount, currency: currency)
        return "\(usedText) of \(limitText)"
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
    func pointsOverPace(now: Date) -> Int? {
        evenPacePercent(now: now).map { Int((Double(usedPercent) - $0).rounded()) }
    }

    /// True when the limit has actually been reached (uses exact spend amounts when present
    /// so near-100% rounding like `$797 / $800` does not falsely report "Limit reached").
    var isAtLimit: Bool {
        if isSpendLimit, let usedAmount, let limitAmount {
            return usedAmount >= limitAmount
        }
        return usedPercent >= 100
    }

    /// Remaining allowance and the rate that would spread it evenly until reset.
    func budgetDescription(now: Date = Date()) -> String? {
        guard !hasReset(now: now), !isAtLimit else { return nil }
        func money(_ amount: Double) -> String {
            let minimum = Self.zeroDecimalCurrencies.contains(Self.normalizedCurrency(currency)) ? 1.0 : 0.01
            if amount < minimum / 2 { return "<" + Self.formatMoney(minimum, currency: currency) }
            return Self.formatMoney(amount, currency: currency)
        }
        let balance: Double
        let left: String
        if isSpendLimit, let usedAmount, let limitAmount {
            balance = limitAmount - usedAmount
            left = money(balance)
        } else {
            balance = 100 - Double(max(0, usedPercent))
            left = "\(isEstimated ? "~" : "")\(Int(balance))%"
        }
        let summary = "\(left) left"
        guard let length, let resetAt, evenPacePercent(now: now) != nil else { return summary }
        let hourly = length < 86_400
        let rate = balance / (resetAt - now.timeIntervalSince1970) * (hourly ? 3_600 : 86_400)
        guard rate.isFinite else { return summary }
        let available = isSpendLimit
            ? money(rate)
            : (rate < 0.1 ? "<0.1%" : "\(Self.formatDecimal(rate, fractionDigits: 1))%")
        return "\(summary) · \(available)/\(hourly ? "hour" : "day") available"
    }

    /// Extrapolate average usage since the start, ignoring bursts in the first 10% of a window.
    func forecastDescription(now: Date = Date()) -> String? {
        guard !isAtLimit, let length, let resetAt, let pace = pace(now: now), pace != .onTrack,
              fillRatio > 0 else { return nil }
        let elapsed = length - (resetAt - now.timeIntervalSince1970)
        guard elapsed >= length * 0.1,
              let early = Self.readableDuration(length - elapsed / fillRatio) else { return nil }
        return "May run out \(early) early"
    }

    /// Usage relative to even pace; nil when the pace is unknown.
    func pace(now: Date = Date()) -> UsagePace? {
        guard let ahead = pointsOverPace(now: now) else { return nil }
        if isAtLimit { return .wellOver }
        guard usedPercent >= UsagePace.minimumUsed else { return .onTrack }
        if ahead >= UsagePace.wellOverMargin { return .wellOver }
        if ahead >= UsagePace.overMargin { return .over }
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
struct UsageGroup: Equatable, Codable, Identifiable {
    let name: String
    let windows: [UsageWindow]

    var id: String { name }

    var isClaudeOrGPT: Bool {
        let family = name.lowercased()
        return family.contains("claude") || family.contains("gpt")
    }
}
