import Combine
import Foundation

/// Global preferences, with recommendations scoped to the profile whose limits were measured.
@MainActor
final class PCodeImplementationRouting: ObservableObject {
    static let shared = PCodeImplementationRouting()

    /// Pcode resolves `-latest` to the newest model of the family (`resolve_latest` in
    /// `src/pcode/models.py`), so a new Opus needs no change here.
    nonisolated static let latestOpus = "claude:claude-opus-latest"
    nonisolated static let preferredWorkers = ["antigravity:gemini-4-neon", latestOpus]
    /// Schema version written to `implementation-routing.json`.
    nonisolated static let schemaVersion = 2
    /// Maximum age of a quota sync before Auto routing treats it as stale.
    /// Mirrored in `src/pcode/implementation_routing.py` (Python); keep in sync.
    nonisolated static let freshnessWindow: TimeInterval = 900
    /// Percentage points below `100 - reserve` required before dropping an active route.
    nonisolated static let clearReserveMargin = 5
    /// Percentage points below `PCodeUsagePace.overMargin` required before dropping an active route.
    nonisolated static let clearPaceMargin = 3
    /// Headroom score advantage another candidate needs to replace the previous worker.
    nonisolated static let workerSwitchMargin: Double = 10

    struct Decision: Codable, Equatable {
        var routes: [String: String]
        var updatedAt: TimeInterval
    }

    /// `mode` is `off` or `auto` (quota spill). A legacy `manual` reads as `off` and is
    /// rewritten on the next save; a legacy `expires_at` is ignored and dropped.
    private struct Configuration: Codable, Equatable {
        var version = PCodeImplementationRouting.schemaVersion
        var mode = "off"
        var models = PCodeImplementationRouting.preferredWorkers
        var reserve = 20
        var profiles: [String: Decision] = [:]

        init(
            version: Int = PCodeImplementationRouting.schemaVersion,
            mode: String = "off",
            models: [String] = PCodeImplementationRouting.preferredWorkers,
            reserve: Int = 20,
            profiles: [String: Decision] = [:]
        ) {
            self.version = version
            self.mode = mode
            self.models = models
            self.reserve = reserve
            self.profiles = profiles
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
            mode = try container.decode(String.self, forKey: .mode)
            models = try container.decode([String].self, forKey: .models)
            if version < 2 {
                // Version 1 saved its default as a pinned Opus.
                models = models.map { $0 == "claude:claude-opus-5-5" ? PCodeImplementationRouting.latestOpus : $0 }
            }
            reserve = try container.decode(Int.self, forKey: .reserve)
            profiles = try container.decode([String: Decision].self, forKey: .profiles)
        }
    }

    @Published private var config: Configuration
    @Published private(set) var summary = "Off"
    @Published private(set) var saveError: String?
    private let url: URL
    private weak var usage: PCodeUsageStore?
    private var timer: AnyCancellable?

    init(directory: URL = PCodeProfileStore.defaultConfigDirURL()) {
        url = directory.appendingPathComponent("implementation-routing.json")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            config = try decoder.decode(Configuration.self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            config = Configuration()
        } catch {
            config = Configuration()
            config.models = []
            saveError = "Could not read routing: \(error.localizedDescription)"
            return
        }
        update(config)
    }

    /// Preview the saved route, not a running worker or the foreground profile's summary.
    func workerRoute(for model: String, profileID: UUID, now: Date = Date()) -> String? {
        guard mode == "auto", let provider = PCodeUsageStore.provider(forModel: model),
              let decision = config.profiles[profileID.uuidString.lowercased()],
              (0..<Self.freshnessWindow).contains(now.timeIntervalSince1970 - decision.updatedAt)
        else { return nil }
        if provider == "antigravity", decision.routes[provider] == nil {
            let name = PCodeSessionMetadataDisplay.splitModel(model).name.lowercased()
            let family = name.contains("claude") || name.contains("gpt") ? "claude" : "gemini"
            return decision.routes["antigravity:\(family)"]
        }
        return decision.routes[provider]
    }

    static func validModel(_ model: String) -> Bool {
        guard let provider = PCodeSessionMetadataDisplay.splitModel(model).provider else { return false }
        return PCodeProfileStore.knownProviderNames.contains(provider) && PCodeProfileStore.isValidFallbackSpec(model)
    }

    var canEnable: Bool { !models.isEmpty }
    var models: [String] {
        get { config.models }
        set {
            var next = config
            next.models = newValue
            update(next)
        }
    }
    var mode: String {
        get { config.mode }
        set {
            var next = config
            next.mode = newValue
            update(next)
        }
    }
    var reserve: Int {
        get { config.reserve }
        set {
            var next = config
            next.reserve = newValue
            update(next)
        }
    }
    /// Quota spill on/off, as `mode` `auto`/`off`.
    var spillEnabled: Bool {
        get { mode == "auto" }
        set { mode = newValue ? "auto" : "off" }
    }

    func refresh(from store: PCodeUsageStore, now: Date) {
        usage = store
        if mode == "auto" { update(config, now: now) }
    }

    /// Periodic tick: recompute routes for resets and, in Auto mode, sync
    /// stale providers across all tracked profiles regardless of window visibility.
    func tick(now: Date = Date()) {
        update(config, now: now)
        if config.mode == "auto", let usage {
            usage.refreshForRouting(models: config.models, now: now)
        }
    }

    private func update(_ preferences: Configuration, now: Date = Date()) {
        var next = preferences
        next.version = Self.schemaVersion
        var seen = Set<String>()
        next.models = next.models.filter { Self.validModel($0) && seen.insert($0).inserted }
        next.reserve = min(100, max(0, next.reserve))
        if next.models.isEmpty || next.mode != "auto" {
            next.mode = "off"
        }
        if next.mode != "auto" || next.models != config.models || next.reserve != config.reserve {
            next.profiles = [:]
        }
        var label = "Off · Workers stay on their usual model."
        if next.mode == "auto" {
            label = "On · Every plan has room right now."
            if let usage {
                for id in usage.routingProfileIDs {
                    let key = id.uuidString.lowercased()
                    let previous = next.profiles[key].flatMap {
                        (0..<Self.freshnessWindow).contains(now.timeIntervalSince1970 - $0.updatedAt) ? $0 : nil
                    }
                    next.profiles[key] = Self.decide(
                        usage: usage,
                        models: next.models,
                        reserve: next.reserve,
                        now: now,
                        profile: id,
                        previous: previous)
                }
                let key = usage.activeProfileID.uuidString.lowercased()
                if let routes = next.profiles[key]?.routes, !routes.isEmpty {
                    label = "On · Conserving quota: " + routes.sorted(by: { $0.key < $1.key }).map { provider, model in
                        "\(PCodeUsageStore.shortName(for: provider)) → \(model)"
                    }.joined(separator: ", ")
                }
            }
        }
        if next != config {
            do {
                let encoder = JSONEncoder()
                encoder.keyEncodingStrategy = .convertToSnakeCase
                encoder.outputFormatting = [.sortedKeys]
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try encoder.encode(next).write(to: url, options: .atomic)
                config = next
                saveError = nil
            } catch {
                saveError = "Could not save routing: \(error.localizedDescription)"
                return
            }
        }
        if next.mode == "auto" {
            // Keep auto routing fresh unattended (hidden windows and background profiles) and
            // recover on reset; the store enforces its 300 s TTL per profile.
            if timer == nil {
                timer = Timer.publish(every: 30, on: .main, in: .common).autoconnect().sink { [weak self] now in
                    guard let self else { return }
                    self.tick(now: now)
                }
            }
        } else { timer = nil }
        if summary != label { summary = label }
    }

    static func decide(
        usage: PCodeUsageStore,
        models: [String],
        reserve: Int,
        now: Date,
        profile: UUID? = nil,
        previous: Decision? = nil
    ) -> Decision? {
        let bucket = usage.displayBucket(for: profile ?? usage.activeProfileID)
        func freshSync(_ provider: String) -> Date? {
            guard let date = bucket.lastUpdatedByProvider[provider],
                  (0..<Self.freshnessWindow).contains(now.timeIntervalSince(date)) else { return nil }
            return date
        }
        func pressured(_ window: PCodeUsageWindow) -> Bool {
            guard !window.hasReset(now: now) else { return false }
            let pace = window.pace(now: now)
            return window.isAtLimit || window.usedPercent >= 100 - reserve || pace == .over || pace == .wellOver
        }
        func isClearlyClear(_ window: PCodeUsageWindow) -> Bool {
            guard !window.hasReset(now: now) else { return true }
            if window.isAtLimit || window.usedPercent >= 100 - reserve - Self.clearReserveMargin {
                return false
            }
            // Same rounded pace signal `pace()` uses, so the two thresholds can't drift apart.
            if window.usedPercent >= PCodeUsagePace.minimumUsed,
               let ahead = window.pointsOverPace(now: now),
               ahead > PCodeUsagePace.overMargin - Self.clearPaceMargin {
                return false
            }
            return true
        }
        func headroom(_ window: PCodeUsageWindow) -> Double {
            let used = Double(window.usedPercent)
            return min((window.evenPacePercent(now: now) ?? 100) - used, 100 - used)
        }
        var routes: [String: String] = [:]
        var oldest = now
        for lead in PCodeUsageStore.orderedProviders {
            guard let synced = freshSync(lead), let limits = bucket.usageByProvider[lead] else { continue }
            // Antigravity's Gemini and Claude/GPT pools can be under different pressure.
            // Never decide for all sessions based on the last model shown in the title bar.
            // The `antigravity:gemini` / `antigravity:claude` claude/gpt-vs-gemini family mapping
            // is mirrored in `src/pcode/implementation_routing.py` (Python); keep in sync.
            let pools: [(key: String, windows: [PCodeUsageWindow])]
            if lead == "antigravity", let groups = limits.groups, !groups.isEmpty {
                pools = ["gemini", "claude"].compactMap { family in
                    let key = "antigravity:\(family)"
                    guard let group = limits.group(forModel: key, fallback: false) else { return nil }
                    return (key, group.windows)
                }
            } else {
                pools = [(lead, limits.windows)]
            }
            for (key, leadWindows) in pools {
                let activeLeadWindows = leadWindows.filter { !$0.hasReset(now: now) }
                guard !activeLeadWindows.isEmpty else { continue }
                let previousWorker = previous?.routes[key]
                let shouldRoute = previousWorker != nil
                    ? !activeLeadWindows.allSatisfy(isClearlyClear)
                    : activeLeadWindows.contains(where: pressured)
                guard shouldRoute, let leadScore = activeLeadWindows.map(headroom).min() else { continue }

                var fallbacks: [String] = []
                var eligibleMeasured: [(model: String, score: Double, measured: Date)] = []
                for model in models {
                    guard let provider = PCodeSessionMetadataDisplay.splitModel(model).provider,
                          provider != lead,
                          !PCodeUsageStore.isLoggedOutError(bucket.errorByProvider[provider]) else { continue }
                    let windows = (bucket.usageByProvider[provider]?.windows(forModel: model) ?? [])
                        .filter { !$0.hasReset(now: now) }
                    guard !windows.isEmpty, let measured = freshSync(provider) else {
                        fallbacks.append(model)
                        continue
                    }
                    // The reserve protects workers too: never spend a worker's last `reserve` percent.
                    guard !windows.contains(where: { $0.isAtLimit || $0.usedPercent >= 100 - reserve }) else { continue }
                    // The tightest window determines headroom. An undated window has
                    // no pace signal, so rank it by remaining quota alone.
                    let score = windows.map(headroom).min()!
                    guard score > leadScore else { continue }
                    eligibleMeasured.append((model, score, measured))
                }

                let chosenModel: String
                let chosenMeasured: Date?
                if let best = eligibleMeasured.reduce(
                    into: (model: String, score: Double, measured: Date)?.none,
                    { current, candidate in
                        if current == nil || candidate.score > current!.score {
                            current = candidate
                        }
                    }
                ) {
                    if let previousWorker,
                       let sticky = eligibleMeasured.first(where: { $0.model == previousWorker }),
                       best.score - sticky.score < Self.workerSwitchMargin - 1e-9 {
                        chosenModel = sticky.model
                        chosenMeasured = sticky.measured
                    } else {
                        chosenModel = best.model
                        chosenMeasured = best.measured
                    }
                } else if let previousWorker, fallbacks.contains(previousWorker) {
                    chosenModel = previousWorker
                    chosenMeasured = nil
                } else if let firstFallback = fallbacks.first {
                    chosenModel = firstFallback
                    chosenMeasured = nil
                } else {
                    continue
                }

                routes[key] = chosenModel
                if let chosenMeasured { oldest = min(oldest, chosenMeasured) }
                oldest = min(oldest, synced)
            }
        }
        // Never renew a recommendation by re-reading cached usage or a local estimate.
        return routes.isEmpty ? nil : Decision(routes: routes, updatedAt: oldest.timeIntervalSince1970)
    }
}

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
    /// The last synced percentage when `usedPercent` is projected from local spend since then.
    /// Never encoded: estimates are recomputed from the ledger, not persisted.
    var syncedPercent: Int? = nil

    var id: String { key }

    var isEstimated: Bool { syncedPercent != nil }

    /// This window with `usedPercent` projected to `percent`.
    func estimated(percent: Int) -> PCodeUsageWindow {
        var copy = PCodeUsageWindow(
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
    fileprivate func pointsOverPace(now: Date) -> Int? {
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

    var isClaudeOrGPT: Bool {
        let family = name.lowercased()
        return family.contains("claude") || family.contains("gpt")
    }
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
        group(forModel: model)?.windows ?? windows
    }

    func group(forModel model: String, fallback: Bool = true) -> PCodeUsageGroup? {
        if provider == "antigravity", let groups, !groups.isEmpty {
            // Antigravity claude/gpt-vs-gemini family mapping is mirrored in
            // `src/pcode/implementation_routing.py` (Python); keep in sync.
            let modelName = PCodeSessionMetadataDisplay.splitModel(model).name.lowercased()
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
    func titleBarWindows(forModel model: String) -> [PCodeUsageWindow] {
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
struct PCodeUsageBaseline: Equatable, Codable {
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

    static func synced(percent: Int, resetAt: Double, cost: Double, previous: PCodeUsageBaseline?) -> PCodeUsageBaseline {
        let sameWindow = previous.map { abs($0.resetAt - resetAt) < sameWindowTolerance } ?? false
        // Saturated windows (e.g. continuing on extra usage at 100%) grow spend with zero
        // percent change; keep the learned rate instead of letting overage crush it toward 0.
        if percent >= 100 {
            return PCodeUsageBaseline(resetAt: resetAt, percent: percent, cost: cost, rate: previous?.rate)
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
        return PCodeUsageBaseline(resetAt: resetAt, percent: percent, cost: cost, rate: rate)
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

/// App-wide cache of subscription quota percentages (`claude`, `openai-codex`, `antigravity`,
/// `grok`) for the title-bar usage gauge and the Plan Usage panel.
///
/// One fetch per provider serves every pane using that provider, with disk caching for
/// instant startup, recent-provider tracking for the title-bar gauge, and TTL /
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
        /// Providers hidden from the Plan Usage panel. The legacy `hiddenProviders` key meant
        /// "hidden from the title-bar pill", which is gone, so it is deliberately not read:
        /// carrying it over would empty the panel for anyone who had tidied the title bar.
        var panelHiddenProviders: Set<String>?
        var baselines: [String: PCodeUsageBaseline]?
    }

    @Published private(set) var usageByProvider: [String: PCodeProviderUsage]
    @Published private(set) var emailByProvider: [String: String]
    @Published private(set) var loadingProviders: Set<String> = []
    @Published private(set) var errorByProvider: [String: String] = [:]
    @Published private(set) var lastUpdatedByProvider: [String: Date]
    @Published private(set) var lastUsedByProvider: [String: Date]
    @Published private(set) var hiddenProviders: Set<String>
    /// `usageByProvider` with windows projected from local ledger spend since their last sync;
    /// only providers with a window that moved appear here.
    @Published private(set) var estimatedUsageByProvider: [String: PCodeProviderUsage] = [:]

    nonisolated static let orderedProviders: [String] = ["claude", "openai-codex", "antigravity", "grok"]
    static let supportedProviders: Set<String> = Set(orderedProviders)
    static let defaultRecentWindowDays: Int = 14
    static let defaultCacheKey = "PCodeUsageStoreCache"

    // Viewing a profile in the drawer can populate a bucket without a session.
    fileprivate var routingProfileIDs: Set<UUID> { Set(directoryByProfile.keys).union([activeProfileID]) }

    func displayBucket(for profile: UUID) -> ProfileBucket {
        if profile != activeProfileID {
            var bucket = bucketsByProfile[profile] ?? ProfileBucket()
            for (provider, projected) in bucket.projections where bucket.usageByProvider[provider] != nil {
                bucket.usageByProvider[provider] = projected
            }
            return bucket
        }
        return ProfileBucket(
            usageByProvider: usageByProvider.merging(estimatedUsageByProvider) { _, projected in projected },
            emailByProvider: emailByProvider, lastUpdatedByProvider: lastUpdatedByProvider,
            errorByProvider: errorByProvider)
    }

    struct ProfileBucket {
        var projections: [String: PCodeProviderUsage] = [:]
        var usageByProvider: [String: PCodeProviderUsage] = [:]
        var emailByProvider: [String: String] = [:]
        var lastUpdatedByProvider: [String: Date] = [:]
        var errorByProvider: [String: String] = [:]
        var lastAttempt: [String: Date] = [:]
    }

    @Published private(set) var activeProfileID: UUID = PCodeProfile.defaultID
    private var bucketsByProfile: [UUID: ProfileBucket] = [:]
    private var directoryByProfile: [UUID: String] = [:]
    private var lastUsedByProviderByProfile: [UUID: [String: Date]] = [:]
    @Published private var loadingKeys: Set<String> = []

    private var lastModelByProvider: [String: String]
    private var lastAttempt: [String: Date] = [:]
    private let ttl: TimeInterval
    private let syncCooldown: TimeInterval
    private let failureBackoff: TimeInterval
    private let routingSource: @MainActor @Sendable () -> PCodeImplementationRouting?
    private var routing: PCodeImplementationRouting? { routingSource() }
    private let recentWindowSeconds: TimeInterval
    private let cacheDefaults: UserDefaults?
    private let cacheKey: String
    private let profileResolver: @MainActor (String) -> UUID
    private let fetcher: (String, String, UUID, @escaping @Sendable (FetchResult) -> Void) -> Void
    private let ledger: PCodeUsageLedger?
    /// Last sync per `profile|provider|group|window`, the starting point for estimates.
    private var baselines: [String: PCodeUsageBaseline] = [:]
    /// Load keys whose `fetcher` call is currently on the stack (distinguishes sync tests from async CLI runs).
    private var dispatchingSyncKeys: Set<String> = []

    /// An estimate at or past this percentage asks for a real sync (after `syncCooldown`).
    static let estimateSyncPercent = 80
    /// An estimate this many points above its last sync asks for a real sync.
    static let estimateSyncDrift = 10

    /// - Parameters:
    ///   - ttl: How old a sync may get before it is refreshed. Between syncs the windows are
    ///     projected from the local usage ledger, so this can be long without the meters going stale.
    ///   - syncCooldown: Minimum sync age before an estimate near the limit, or far from its
    ///     last sync, forces a refresh.
    ///   - ledger: Usage ledger to project from; defaults to pcode's own ledger unless a test
    ///     `fetcher` is injected.
    nonisolated convenience init(
        routing: @escaping @MainActor @Sendable () -> PCodeImplementationRouting? = { nil },
        ttl: TimeInterval = 300,
        syncCooldown: TimeInterval = 60,
        failureBackoff: TimeInterval = 120,
        recentWindowDays: Int = PCodeUsageStore.defaultRecentWindowDays,
        cacheDefaults: UserDefaults? = .standard,
        cacheKey: String = PCodeUsageStore.defaultCacheKey,
        profileResolver: (@MainActor (String) -> UUID)? = nil,
        ledger: PCodeUsageLedger? = nil,
        fetcher: ((String, String, @escaping @Sendable (FetchResult) -> Void) -> Void)? = nil
    ) {
        self.init(
            routing: routing,
            ttl: ttl,
            syncCooldown: syncCooldown,
            failureBackoff: failureBackoff,
            recentWindowDays: recentWindowDays,
            cacheDefaults: cacheDefaults,
            cacheKey: cacheKey,
            profileResolver: profileResolver,
            ledger: ledger,
            resolvedFetcher: fetcher.map { custom in
                { provider, directory, _, completion in
                    custom(provider, directory, completion)
                }
            })
    }

    nonisolated convenience init(
        routing: @escaping @MainActor @Sendable () -> PCodeImplementationRouting? = { nil },
        ttl: TimeInterval = 300,
        syncCooldown: TimeInterval = 60,
        failureBackoff: TimeInterval = 120,
        recentWindowDays: Int = PCodeUsageStore.defaultRecentWindowDays,
        cacheDefaults: UserDefaults? = .standard,
        cacheKey: String = PCodeUsageStore.defaultCacheKey,
        profileResolver: (@MainActor (String) -> UUID)? = nil,
        ledger: PCodeUsageLedger? = nil,
        profileFetcher: @escaping (String, String, UUID, @escaping @Sendable (FetchResult) -> Void) -> Void
    ) {
        self.init(
            routing: routing,
            ttl: ttl,
            syncCooldown: syncCooldown,
            failureBackoff: failureBackoff,
            recentWindowDays: recentWindowDays,
            cacheDefaults: cacheDefaults,
            cacheKey: cacheKey,
            profileResolver: profileResolver,
            ledger: ledger,
            resolvedFetcher: profileFetcher)
    }

    private nonisolated init(
        routing: @escaping @MainActor @Sendable () -> PCodeImplementationRouting?,
        ttl: TimeInterval,
        syncCooldown: TimeInterval,
        failureBackoff: TimeInterval,
        recentWindowDays: Int,
        cacheDefaults: UserDefaults?,
        cacheKey: String,
        profileResolver: (@MainActor (String) -> UUID)?,
        ledger: PCodeUsageLedger?,
        resolvedFetcher: ((String, String, UUID, @escaping @Sendable (FetchResult) -> Void) -> Void)?
    ) {
        self.routingSource = routing
        self.ttl = ttl
        self.syncCooldown = syncCooldown
        self.ledger = ledger ?? (resolvedFetcher == nil ? PCodeUsageLedger(path: PCodeUsageLedger.defaultPath()) : nil)
        self.failureBackoff = failureBackoff
        self.recentWindowSeconds = TimeInterval(max(1, recentWindowDays)) * 86_400
        self.cacheDefaults = cacheDefaults
        self.cacheKey = cacheKey
        self.profileResolver = profileResolver ?? { PCodeProfileStore.shared.profile(forProject: $0).id }
        if let resolvedFetcher {
            self.fetcher = resolvedFetcher
        } else {
            self.fetcher = Self.fetchFromCLI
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
        let initialLastUsed = decoded?.lastUsedByProvider.filter { Self.supportedProviders.contains($0.key) } ?? [:]
        self._usageByProvider = Published(initialValue: initialUsage)
        self._emailByProvider = Published(initialValue: initialEmails)
        self._lastUpdatedByProvider = Published(initialValue: decoded?.lastUpdatedByProvider.filter { Self.supportedProviders.contains($0.key) } ?? [:])
        // Not seeded into `lastUsedByProviderByProfile`: the persisted map mixes every profile.
        self._lastUsedByProvider = Published(initialValue: initialLastUsed)
        self.lastModelByProvider = decoded?.lastModelByProvider.filter { Self.supportedProviders.contains($0.key) } ?? [:]
        self._hiddenProviders = Published(initialValue: (decoded?.panelHiddenProviders ?? []).filter { Self.supportedProviders.contains($0) })
        if let savedBaselines = decoded?.baselines {
            let prefix = "\(PCodeProfile.defaultID.uuidString)|"
            self.baselines = savedBaselines.filter { $0.key.hasPrefix(prefix) }
        }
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
        case "grok": return "Grok Build"
        default: return provider
        }
    }

    nonisolated static func shortName(for provider: String) -> String {
        switch provider {
        case "claude": return "Claude"
        case "openai-codex": return "Codex"
        case "antigravity": return "AGY"
        case "grok": return "Grok"
        default: return provider
        }
    }

    /// Record that the user has a session on `model` so its provider is automatically
    /// counts toward the title-bar gauge and background syncs for `recentWindowDays`.
    func recordUsage(forModel model: String, now: Date = Date()) {
        guard let provider = Self.provider(forModel: model) else { return }
        let previousProfileUsed = lastUsedByProviderByProfile[activeProfileID]?[provider]
        if previousProfileUsed.map({ abs(now.timeIntervalSince($0)) >= 60 }) ?? true {
            lastUsedByProviderByProfile[activeProfileID, default: [:]][provider] = now
        }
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

    /// Providers the title-bar gauge and background syncs follow, in canonical order: the
    /// active pane's provider (if supported and not hidden) plus any other non-hidden
    /// provider used within `recentWindowSeconds`.
    func recentProviders(activeModel: String, now: Date = Date()) -> [String] {
        let activeProvider = Self.provider(forModel: activeModel)
        return Self.orderedProviders.filter { provider in
            guard !hiddenProviders.contains(provider) else { return false }
            if provider == activeProvider { return true }
            guard let lastUsed = lastUsedByProvider[provider] else { return false }
            return now.timeIntervalSince(lastUsed) <= recentWindowSeconds
        }
    }

    /// Whether any plan has usage on the active profile. A logged-out provider's usage is
    /// evicted, so false means no subscription is signed in.
    var hasSignedInPlan: Bool { !usageByProvider.isEmpty }

    /// Providers the Plan Usage panel may show, in canonical order (hidden ones left out).
    var popoverProviders: [String] {
        Self.orderedProviders.filter { !hiddenProviders.contains($0) }
    }

    func windows(forModel model: String) -> [PCodeUsageWindow] {
        guard let provider = Self.provider(forModel: model) else { return [] }
        return windows(forProvider: provider, activeModel: model)
    }

    /// The provider's usage as displayed: projected between syncs when local spend moved it.
    func displayUsage(forProvider provider: String) -> PCodeProviderUsage? {
        estimatedUsageByProvider[provider] ?? usageByProvider[provider]
    }

    func windows(forProvider provider: String, activeModel: String? = nil) -> [PCodeUsageWindow] {
        guard let usage = displayUsage(forProvider: provider) else { return [] }
        if let activeModel, Self.provider(forModel: activeModel) == provider {
            return usage.windows(forModel: activeModel)
        }
        return usage.windows(forModel: lastModelByProvider[provider] ?? "")
    }

    func titleBarWindows(forProvider provider: String, activeModel: String? = nil) -> [PCodeUsageWindow] {
        guard let usage = displayUsage(forProvider: provider) else { return [] }
        return usage.titleBarWindows(forModel: usageModel(forProvider: provider, activeModel: activeModel))
    }

    func usageModel(forProvider provider: String, activeModel: String?) -> String {
        if let activeModel, Self.provider(forModel: activeModel) == provider { return activeModel }
        return lastModelByProvider[provider] ?? ""
    }

    func email(forProvider provider: String) -> String? {
        PCodeProviderUsage.normalizedEmail(emailByProvider[provider]) ?? usageByProvider[provider]?.displayEmail
    }

    /// True once a sync is overdue: a full `ttl` past when the next one was due, so the meters
    /// dim only when syncing is failing, not while a routine refresh is in flight.
    func isStale(provider: String, profileID: UUID? = nil, now: Date = Date()) -> Bool {
        let id = profileID ?? activeProfileID
        let dates = id == activeProfileID ? lastUpdatedByProvider : bucketsByProfile[id]?.lastUpdatedByProvider
        guard let updated = dates?[provider] else { return true }
        return now.timeIntervalSince(updated) >= ttl * 2
    }

    var latestUpdate: Date? {
        lastUpdatedByProvider.values.max()
    }

    var isRefreshingAny: Bool {
        !loadingProviders.isEmpty
    }

    /// Switch the displayed usage state to the profile for `directory` if it changed.
    func switchProfileIfNeeded(forDirectory directory: String) {
        let targetID = profileResolver(directory)
        if !directory.isEmpty {
            directoryByProfile[targetID] = directory
        }
        guard targetID != activeProfileID else { return }
        bucketsByProfile[activeProfileID] = ProfileBucket(
            projections: estimatedUsageByProvider,
            usageByProvider: usageByProvider,
            emailByProvider: emailByProvider,
            lastUpdatedByProvider: lastUpdatedByProvider,
            errorByProvider: errorByProvider,
            lastAttempt: lastAttempt
        )
        activeProfileID = targetID
        // The caller's refresh recomputes these for the new profile.
        estimatedUsageByProvider = [:]
        let bucket = bucketsByProfile[targetID] ?? ProfileBucket()
        usageByProvider = bucket.usageByProvider
        emailByProvider = bucket.emailByProvider
        lastUpdatedByProvider = bucket.lastUpdatedByProvider
        errorByProvider = bucket.errorByProvider
        lastAttempt = bucket.lastAttempt
        loadingProviders = loadingProviders(for: targetID)
    }

    /// Refresh the active model's provider in the background when the cache is missing or stale.
    func refreshIfNeeded(
        forModel model: String,
        directory: String,
        now: Date = Date()
    ) {
        switchProfileIfNeeded(forDirectory: directory)
        recordUsage(forModel: model, now: now)
        guard let provider = Self.provider(forModel: model) else {
            updateEstimates(directory: nil, syncProviders: [], now: now)
            return
        }
        refreshProvider(provider, directory: directory, force: false, now: now)
        updateEstimates(directory: directory, syncProviders: [provider], now: now)
    }

    /// Refresh the active provider and all recently-used providers when missing or stale.
    func refreshRecentIfNeeded(
        activeModel: String,
        directory: String,
        now: Date = Date()
    ) {
        switchProfileIfNeeded(forDirectory: directory)
        recordUsage(forModel: activeModel, now: now)
        var recent = recentProviders(activeModel: activeModel, now: now)
        if let routing, routing.mode == "auto" {
            for provider in routing.models.compactMap(Self.provider(forModel:)) where !recent.contains(provider) {
                recent.append(provider)
            }
        }
        for provider in recent {
            refreshProvider(provider, directory: directory, force: false, now: now)
        }
        updateEstimates(directory: directory, syncProviders: Set(recent), now: now)
    }

    func loadingProviders(for profile: UUID) -> Set<String> {
        Set(Self.orderedProviders.filter { loadingKeys.contains("\(profile.uuidString):\($0)") })
    }

    /// A monitoring pin must never switch the title bar's profile or record session activity.
    func refreshDrawer(profileID: UUID, directory: String, force: Bool = false, now: Date = Date()) {
        if profileID == profileResolver(directory) {
            refreshAll(directory: directory, force: force, now: now)
            return
        }
        let source = directoryByProfile[profileID] ?? NSHomeDirectory()
        for provider in Self.orderedProviders {
            refreshProvider(provider, directory: source, profileID: profileID, force: force, now: now)
        }
        updateEstimates(for: profileID, directory: source, syncProviders: Self.supportedProviders, now: now)
    }

    /// Refresh all supported providers (used when opening the popover or clicking Refresh).
    func refreshAll(directory: String, force: Bool = false, now: Date = Date()) {
        switchProfileIfNeeded(forDirectory: directory)
        for provider in Self.orderedProviders {
            refreshProvider(provider, directory: directory, force: force, now: now)
        }
        updateEstimates(
            directory: directory,
            syncProviders: Set(Self.orderedProviders),
            now: now)
    }

    /// How recently a lead provider must have been used in a profile for Auto routing to keep
    /// syncing that profile unattended. Bounds background CLI syncs to profiles still in use.
    static let routingActivityWindow: TimeInterval = 3600

    /// Sync the providers Auto implementation routing needs for every profile with a recently
    /// used lead, without changing `activeProfileID`, respecting each profile's TTL and backoff.
    func refreshForRouting(models: [String], now: Date = Date()) {
        let workerProviders = models.compactMap(Self.provider(forModel:))
        for profileID in routingProfileIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let directory = directoryByProfile[profileID] else { continue }
            var providers = Self.orderedProviders.filter { provider in
                guard let lastUsed = lastUsedByProviderByProfile[profileID]?[provider] else { return false }
                return (0...Self.routingActivityWindow).contains(now.timeIntervalSince(lastUsed))
            }
            // No lead in use here: nothing to route, so don't spend syncs on its workers.
            guard !providers.isEmpty else { continue }
            for provider in workerProviders where !providers.contains(provider) {
                providers.append(provider)
            }
            for provider in providers {
                refreshProvider(provider, directory: directory, profileID: profileID, force: false, now: now)
            }
        }
    }

    private func refreshProvider(
        _ provider: String,
        directory: String,
        profileID: UUID? = nil,
        minAge: TimeInterval? = nil,
        force: Bool,
        now: Date
    ) {
        guard Self.supportedProviders.contains(provider) else { return }
        let requestProfileID = profileID ?? activeProfileID
        let isCurrentAtStart = requestProfileID == activeProfileID
        let loadKey = "\(requestProfileID.uuidString):\(provider)"
        guard !loadingKeys.contains(loadKey) else { return }
        let existingAttempt = isCurrentAtStart
            ? lastAttempt[provider]
            : bucketsByProfile[requestProfileID]?.lastAttempt[provider]
        let existingUpdated = isCurrentAtStart
            ? lastUpdatedByProvider[provider]
            : bucketsByProfile[requestProfileID]?.lastUpdatedByProvider[provider]
        if !force {
            if let attempt = existingAttempt,
               existingUpdated.map({ attempt > $0 }) ?? true {
                if now.timeIntervalSince(attempt) < failureBackoff { return }
            } else if let success = existingUpdated {
                if now.timeIntervalSince(success) < (minAge ?? ttl) { return }
            }
        }

        loadingKeys.insert(loadKey)
        if isCurrentAtStart {
            loadingProviders.insert(provider)
            lastAttempt[provider] = now
        } else {
            var bucket = bucketsByProfile[requestProfileID] ?? ProfileBucket()
            bucket.lastAttempt[provider] = now
            bucketsByProfile[requestProfileID] = bucket
        }
        let startedAt = Date()
        dispatchingSyncKeys.insert(loadKey)
        defer { dispatchingSyncKeys.remove(loadKey) }
        fetcher(provider, directory, requestProfileID) { [weak self] result in
            let apply: @MainActor () -> Void = {
                guard let self else { return }
                let completedAt = self.dispatchingSyncKeys.contains(loadKey)
                    ? now
                    : now.addingTimeInterval(max(0, Date().timeIntervalSince(startedAt)))
                self.loadingKeys.remove(loadKey)
                let isCurrent = self.activeProfileID == requestProfileID
                if isCurrent {
                    self.loadingProviders.remove(provider)
                }
                defer {
                    self.routing?.refresh(from: self, now: completedAt)
                }
                switch result {
                case .success(let usage):
                    let email = usage.displayEmail
                    if usage.hasLimits {
                        let existingEmail = isCurrent
                            ? (self.usageByProvider[provider]?.displayEmail
                                ?? PCodeProviderUsage.normalizedEmail(self.emailByProvider[provider]))
                            : (self.bucketsByProfile[requestProfileID]?.usageByProvider[provider]?.displayEmail
                                ?? PCodeProviderUsage.normalizedEmail(
                                    self.bucketsByProfile[requestProfileID]?.emailByProvider[provider]))
                        if let email, let existingEmail,
                           existingEmail.caseInsensitiveCompare(email) != .orderedSame {
                            self.clearBaselines(profileID: requestProfileID, provider: provider)
                        }
                        self.recordBaselines(for: usage, profileID: requestProfileID, now: completedAt)
                        if isCurrent {
                            self.usageByProvider[provider] = usage
                            self.emailByProvider[provider] = email
                            self.lastUpdatedByProvider[provider] = completedAt
                            self.errorByProvider.removeValue(forKey: provider)
                            if requestProfileID == PCodeProfile.defaultID {
                                self.saveCache()
                            }
                            self.updateEstimates(directory: nil, syncProviders: [], now: completedAt)
                        } else {
                            var bucket = self.bucketsByProfile[requestProfileID] ?? ProfileBucket()
                            bucket.projections.removeValue(forKey: provider)
                            bucket.usageByProvider[provider] = usage
                            bucket.emailByProvider[provider] = email
                            bucket.lastUpdatedByProvider[provider] = completedAt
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
                            bucket.projections.removeValue(forKey: provider)
                            bucket.usageByProvider.removeValue(forKey: provider)
                            bucket.lastUpdatedByProvider.removeValue(forKey: provider)
                            bucket.emailByProvider[provider] = email
                            bucket.errorByProvider[provider] = noLimitsMessage
                            self.bucketsByProfile[requestProfileID] = bucket
                            self.clearBaselines(profileID: requestProfileID, provider: provider)
                            if self.lastUsedByProviderByProfile[requestProfileID]?[provider].map({ $0 <= now }) ?? false {
                                self.lastUsedByProviderByProfile[requestProfileID]?.removeValue(forKey: provider)
                            }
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
                            bucket.projections.removeValue(forKey: provider)
                            bucket.usageByProvider.removeValue(forKey: provider)
                            bucket.lastUpdatedByProvider.removeValue(forKey: provider)
                            self.clearBaselines(profileID: requestProfileID, provider: provider)
                            if self.lastUsedByProviderByProfile[requestProfileID]?[provider].map({ $0 <= now }) ?? false {
                                self.lastUsedByProviderByProfile[requestProfileID]?.removeValue(forKey: provider)
                            }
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

    // MARK: - Estimates between syncs

    /// Window lengths the ledger can attribute spend to (mirrors `pcode.usage_ledger.WINDOW_LENGTHS`).
    nonisolated static let estimatedWindowLengths: [String: Double] = ["5h": 5 * 3600, "weekly": 7 * 86_400]

    /// Start of `window` if it is a 5h or weekly quota window that is still running at `now`
    /// (mirrors `pcode.usage_ledger.window_bounds`).
    nonisolated static func estimateWindowStart(_ window: PCodeUsageWindow, now: Double) -> Double? {
        guard !window.isSpendLimit,
              let length = estimatedWindowLengths[window.key],
              let resetAt = window.resetAt, resetAt.isFinite
        else { return nil }
        let remaining = resetAt - now
        guard remaining > 0, remaining <= length * 1.02 else { return nil }
        return resetAt - length
    }

    private static func baselineKey(profileID: UUID, provider: String, group: String?, window: String) -> String {
        "\(profileID.uuidString)|\(provider)|\(group ?? "")|\(window)"
    }

    private func clearBaselines(profileID: UUID, provider: String) {
        let prefix = "\(profileID.uuidString)|\(provider)|"
        baselines = baselines.filter { !$0.key.hasPrefix(prefix) }
    }

    /// Antigravity tracks Gemini separately from Claude / GPT in `groups`, matching
    /// `PCodeProviderUsage.windows(forModel:)`.
    private static func usesGroups(_ usage: PCodeProviderUsage) -> Bool {
        usage.provider == "antigravity" && !(usage.groups ?? []).isEmpty
    }

    /// Remember each window's percentage and ledger cost at this sync.
    private func recordBaselines(for usage: PCodeProviderUsage, profileID: UUID, now: Date) {
        guard let ledger else { return }
        let connection = ledger.open()
        if connection == nil && FileManager.default.fileExists(atPath: ledger.path) {
            // The ledger exists but could not be opened; avoid recording a bogus zero cost.
            return
        }
        let nowTS = now.timeIntervalSince1970
        let tracked: [(group: String?, window: PCodeUsageWindow)] = Self.usesGroups(usage)
            ? (usage.groups ?? []).flatMap { group in group.windows.map { (group.name, $0) } }
            : usage.windows.map { (nil, $0) }
        for (group, window) in tracked {
            guard let start = Self.estimateWindowStart(window, now: nowTS),
                  let resetAt = window.resetAt
            else { continue }
            let cost: Double
            if let connection {
                guard let measured = connection.cost(
                    profileID: profileID, provider: usage.provider, from: start, to: nowTS, group: group)
                else { continue }
                cost = measured
            } else {
                // Before the first local turn creates the ledger file, pcode spend is 0;
                // recording that baseline keeps prior external usage out of the next sync's rate.
                cost = 0
            }
            let key = Self.baselineKey(profileID: profileID, provider: usage.provider, group: group, window: window.key)
            baselines[key] = .synced(percent: window.usedPercent, resetAt: resetAt, cost: cost, previous: baselines[key])
        }
    }

    /// Project a profile's windows from ledger spend since their last sync. When
    /// `directory` is given, an estimate near the limit or far from its sync triggers a real
    /// sync for providers in `syncProviders` once `syncCooldown` has passed.
    private func updateEstimates(
        for target: UUID? = nil,
        directory: String?,
        syncProviders: Set<String>,
        now: Date
    ) {
        defer { routing?.refresh(from: self, now: now) }
        guard let ledger else { return }
        let connection = ledger.open()
        let nowTS = now.timeIntervalSince1970
        let profileID = target ?? activeProfileID
        let active = profileID == activeProfileID
        let usageByProvider = active ? self.usageByProvider : bucketsByProfile[profileID]?.usageByProvider ?? [:]
        let lastUpdatedByProvider = active ? self.lastUpdatedByProvider : bucketsByProfile[profileID]?.lastUpdatedByProvider ?? [:]
        var estimated: [String: PCodeProviderUsage] = [:]
        var needsSync: [String] = []

        for provider in Self.orderedProviders {
            guard let usage = usageByProvider[provider] else { continue }
            var drifted = false
            func project(_ window: PCodeUsageWindow, group: String?) -> PCodeUsageWindow {
                if let resetAt = window.resetAt,
                   let updated = lastUpdatedByProvider[provider],
                   window.hasReset(now: now),
                   window.usedPercent > 0,
                   updated.timeIntervalSince1970 < resetAt {
                    drifted = true
                }
                let key = Self.baselineKey(profileID: profileID, provider: provider, group: group, window: window.key)
                guard let connection,
                      let start = Self.estimateWindowStart(window, now: nowTS),
                      let baseline = baselines[key],
                      baseline.resetAt == window.resetAt,
                      baseline.percent == window.usedPercent,
                      let cost = connection.cost(
                          profileID: profileID, provider: provider, from: start, to: nowTS, group: group),
                      let percent = baseline.estimate(cost: cost),
                      percent > window.usedPercent
                else { return window }
                let projected = window.estimated(percent: percent)
                let projectedPace = projected.pace(now: now)
                if percent >= Self.estimateSyncPercent
                    || percent - window.usedPercent >= Self.estimateSyncDrift
                    || (projectedPace != window.pace(now: now) && projectedPace != nil && projectedPace != .onTrack) {
                    drifted = true
                }
                return projected
            }

            let projected: PCodeProviderUsage
            if Self.usesGroups(usage), let groups = usage.groups {
                let projectedGroups = groups.map { group in
                    PCodeUsageGroup(name: group.name, windows: group.windows.map { project($0, group: group.name) })
                }
                projected = PCodeProviderUsage(
                    provider: provider,
                    windows: usage.windows.isEmpty ? [] : projectedGroups[0].windows,
                    groups: projectedGroups,
                    email: usage.email)
            } else {
                projected = PCodeProviderUsage(
                    provider: provider,
                    windows: usage.windows.map { project($0, group: nil) },
                    groups: usage.groups,
                    email: usage.email)
            }
            if projected != usage {
                estimated[provider] = projected
            }
            if drifted && syncProviders.contains(provider) {
                needsSync.append(provider)
            }
        }

        if active {
            if estimated != estimatedUsageByProvider { estimatedUsageByProvider = estimated }
        } else if bucketsByProfile[profileID]?.projections != estimated {
            objectWillChange.send()
            bucketsByProfile[profileID]?.projections = estimated
        }
        if let directory {
            for provider in needsSync {
                refreshProvider(provider, directory: directory, profileID: profileID,
                                minAge: syncCooldown, force: false, now: now)
            }
        }
    }

    private func evictProvider(_ provider: String, ifUsedAtOrBefore cutoff: Date) {
        usageByProvider.removeValue(forKey: provider)
        estimatedUsageByProvider.removeValue(forKey: provider)
        lastUpdatedByProvider.removeValue(forKey: provider)
        clearBaselines(profileID: activeProfileID, provider: provider)
        if lastUsedByProviderByProfile[activeProfileID]?[provider].map({ $0 <= cutoff }) ?? false {
            lastUsedByProviderByProfile[activeProfileID]?.removeValue(forKey: provider)
        }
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
        if activeProfileID == PCodeProfile.defaultID {
            defaultUsage = usageByProvider
            defaultEmails = emailByProvider
            defaultUpdated = lastUpdatedByProvider
        } else {
            let bucket = bucketsByProfile[PCodeProfile.defaultID]
            defaultUsage = bucket?.usageByProvider ?? [:]
            defaultEmails = bucket?.emailByProvider ?? [:]
            defaultUpdated = bucket?.lastUpdatedByProvider ?? [:]
        }
        let defaultPrefix = "\(PCodeProfile.defaultID.uuidString)|"
        let defaultBaselines = baselines.filter { $0.key.hasPrefix(defaultPrefix) }
        let payload = PersistedCache(
            usageByProvider: defaultUsage,
            emailByProvider: defaultEmails,
            lastUpdatedByProvider: defaultUpdated,
            lastUsedByProvider: lastUsedByProvider,
            lastModelByProvider: lastModelByProvider,
            panelHiddenProviders: hiddenProviders,
            baselines: defaultBaselines.isEmpty ? nil : defaultBaselines)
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
        completion: @escaping @Sendable (CLIProcessResult) -> Void
    ) {
        let timeoutSeconds: TimeInterval = 35.0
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
            let errText = PCodeCLIOutput(
                stdout: "",
                stderr: String(decoding: result.stderr, as: UTF8.self),
                status: result.exitCode).errorMessage
            let failureEmail = (try? JSONDecoder().decode(PCodeProviderUsage.self, from: result.stdout))?.displayEmail
            completion(.failure(errText, email: failureEmail))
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
