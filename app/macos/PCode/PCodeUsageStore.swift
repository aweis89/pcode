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

/// One quota window (e.g. `5h` or `wk`) for a subscription provider.
struct PCodeUsageWindow: Equatable, Codable, Identifiable {
    let key: String
    let label: String
    let usedPercent: Int
    let resetAt: Double?

    var id: String { key }

    init(key: String, label: String, usedPercent: Int, resetAt: Double? = nil) {
        self.key = key
        self.label = label
        self.usedPercent = usedPercent
        self.resetAt = resetAt
    }

    private enum CodingKeys: String, CodingKey {
        case key
        case label
        case usedPercent = "used_percent"
        case resetAt = "reset_at"
    }

    /// Label shown in the titlebar pill. For the weekly window, replaces the static `wk`
    /// with the compact time remaining until reset (e.g. `6d5h`) when `resetAt` is in the future.
    func displayLabel(now: Date = Date()) -> String {
        countdownLabel(now: now) ?? label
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
        default: return label
        }
    }

    /// Relative reset text for the usage popover (e.g. `resets in 2h 14m`).
    func resetDescription(now: Date = Date()) -> String? {
        guard let resetAt,
              let formatted = Self.readableDuration(resetAt - now.timeIntervalSince1970)
        else { return nil }
        return "resets in \(formatted)"
    }

    /// The window's length, for the keys whose length is known.
    var length: TimeInterval? {
        switch key {
        case "5h": return 5 * 3_600
        case "weekly": return 7 * 86_400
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

    /// Usage relative to even pace; nil when the pace is unknown.
    func pace(now: Date = Date()) -> PCodeUsagePace? {
        guard let ahead = pointsOverPace(now: now) else { return nil }
        if usedPercent >= 100 { return .wellOver }
        guard usedPercent >= PCodeUsagePace.minimumUsed else { return .onTrack }
        if ahead >= PCodeUsagePace.wellOverMargin { return .wellOver }
        if ahead >= PCodeUsagePace.overMargin { return .over }
        return .onTrack
    }

    /// Tooltip for a window's row (e.g. `12 points over even pace`).
    func paceDescription(now: Date = Date()) -> String? {
        guard let ahead = pointsOverPace(now: now) else { return nil }
        if usedPercent >= 100 { return "Limit reached" }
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
    }

    @Published private(set) var usageByProvider: [String: PCodeProviderUsage]
    @Published private(set) var emailByProvider: [String: String]
    @Published private(set) var loadingProviders: Set<String> = []
    @Published private(set) var errorByProvider: [String: String] = [:]
    @Published private(set) var lastUpdatedByProvider: [String: Date]
    @Published private(set) var lastUsedByProvider: [String: Date]
    @Published private(set) var hiddenProviders: Set<String>

    static let orderedProviders: [String] = ["claude", "openai-codex", "antigravity"]
    static let supportedProviders: Set<String> = Set(orderedProviders)
    static let defaultRecentWindowDays: Int = 14
    static let defaultCacheKey = "PCodeUsageStoreCache"

    private struct ProfileBucket {
        var usageByProvider: [String: PCodeProviderUsage] = [:]
        var emailByProvider: [String: String] = [:]
        var lastUpdatedByProvider: [String: Date] = [:]
        var errorByProvider: [String: String] = [:]
        var lastAttempt: [String: Date] = [:]
    }

    @Published private(set) var activeProfileID: UUID = PCodeProfile.defaultID
    private var bucketsByProfile: [UUID: ProfileBucket] = [:]
    private var loadingKeys: Set<String> = []

    private var lastModelByProvider: [String: String]
    private var lastAttempt: [String: Date] = [:]
    private let ttl: TimeInterval
    private let turnRefreshCooldown: TimeInterval
    private let failureBackoff: TimeInterval
    private let recentWindowSeconds: TimeInterval
    private let cacheDefaults: UserDefaults?
    private let cacheKey: String
    private let fetcher: (String, String, UUID, @escaping @Sendable (FetchResult) -> Void) -> Void

    nonisolated init(
        ttl: TimeInterval = 180,
        turnRefreshCooldown: TimeInterval = 60,
        failureBackoff: TimeInterval = 120,
        recentWindowDays: Int = PCodeUsageStore.defaultRecentWindowDays,
        cacheDefaults: UserDefaults? = .standard,
        cacheKey: String = PCodeUsageStore.defaultCacheKey,
        fetcher: ((String, String, @escaping @Sendable (FetchResult) -> Void) -> Void)? = nil
    ) {
        self.ttl = ttl
        self.turnRefreshCooldown = turnRefreshCooldown
        self.failureBackoff = failureBackoff
        self.recentWindowSeconds = TimeInterval(max(1, recentWindowDays)) * 86_400
        self.cacheDefaults = cacheDefaults
        self.cacheKey = cacheKey
        if let fetcher {
            self.fetcher = { provider, directory, _, completion in
                fetcher(provider, directory, completion)
            }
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
        self._usageByProvider = Published(initialValue: initialUsage)
        self._emailByProvider = Published(initialValue: initialEmails)
        self._lastUpdatedByProvider = Published(initialValue: decoded?.lastUpdatedByProvider.filter { Self.supportedProviders.contains($0.key) } ?? [:])
        self._lastUsedByProvider = Published(initialValue: decoded?.lastUsedByProvider.filter { Self.supportedProviders.contains($0.key) } ?? [:])
        self.lastModelByProvider = decoded?.lastModelByProvider.filter { Self.supportedProviders.contains($0.key) } ?? [:]
        self._hiddenProviders = Published(initialValue: (decoded?.hiddenProviders ?? []).filter { Self.supportedProviders.contains($0) })
    }

    static func provider(forModel model: String) -> String? {
        guard let provider = PCodeSessionMetadataDisplay.splitModel(model).provider,
              supportedProviders.contains(provider)
        else { return nil }
        return provider
    }

    static func displayName(for provider: String) -> String {
        switch provider {
        case "claude": return "Claude Code"
        case "openai-codex": return "Codex"
        case "antigravity": return "Antigravity"
        default: return provider
        }
    }

    static func shortName(for provider: String) -> String {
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
        !loadingProviders.isEmpty
    }

    /// Switch the displayed usage state to the profile for `directory` if it changed.
    func switchProfileIfNeeded(forDirectory directory: String) {
        let targetID = PCodeProfileStore.shared.profile(forProject: directory).id
        guard targetID != activeProfileID else { return }
        bucketsByProfile[activeProfileID] = ProfileBucket(
            usageByProvider: usageByProvider,
            emailByProvider: emailByProvider,
            lastUpdatedByProvider: lastUpdatedByProvider,
            errorByProvider: errorByProvider,
            lastAttempt: lastAttempt
        )
        activeProfileID = targetID
        let bucket = bucketsByProfile[targetID] ?? ProfileBucket()
        usageByProvider = bucket.usageByProvider
        emailByProvider = bucket.emailByProvider
        lastUpdatedByProvider = bucket.lastUpdatedByProvider
        errorByProvider = bucket.errorByProvider
        lastAttempt = bucket.lastAttempt
        loadingProviders = Set(
            Self.orderedProviders.filter { loadingKeys.contains("\(targetID.uuidString):\($0)") }
        )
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
    }

    /// Refresh all supported providers (used when opening the popover or clicking Refresh).
    func refreshAll(directory: String, force: Bool = false, now: Date = Date()) {
        switchProfileIfNeeded(forDirectory: directory)
        for provider in Self.orderedProviders {
            refreshProvider(provider, directory: directory, afterTurn: false, force: force, now: now)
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
        let payload = PersistedCache(
            usageByProvider: defaultUsage,
            emailByProvider: defaultEmails,
            lastUpdatedByProvider: defaultUpdated,
            lastUsedByProvider: lastUsedByProvider,
            lastModelByProvider: lastModelByProvider,
            hiddenProviders: hiddenProviders)
        if let data = try? JSONEncoder().encode(payload) {
            defaults.set(data, forKey: cacheKey)
        }
    }

    // MARK: - CLI Fetcher

    nonisolated private static func fetchFromCLI(
        provider: String,
        directory: String,
        profileID: UUID,
        completion: @escaping @Sendable (FetchResult) -> Void
    ) {
        DispatchQueue.global(qos: .utility).async {
            var isDir: ObjCBool = false
            let dir = (FileManager.default.fileExists(atPath: directory, isDirectory: &isDir) && isDir.boolValue)
                ? directory
                : NSHomeDirectory()
            PCodeWorkspaceMode.awaitLoginShellCache(timeout: 2.0)
            let launch = PCodeWorkspaceMode.launchConfig(
                ["--usage-json", provider, "--profile", profileID.uuidString],
                directory: dir
            )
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
            let finish: @Sendable (FetchResult) -> Void = { result in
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
                finish(.failure("Timed out"))
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 35.0, execute: timeout)
            defer { timeout.cancel() }

            do {
                try proc.run()
            } catch {
                finish(.failure("Could not run pcode"))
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

            if proc.terminationStatus == 0,
               let decoded = try? JSONDecoder().decode(PCodeProviderUsage.self, from: data) {
                finish(.success(decoded))
                return
            }

            let errText = String(data: stderrBox.get(), encoding: .utf8)?
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first(where: { !$0.isEmpty })
            let failureEmail = (try? JSONDecoder().decode(PCodeProviderUsage.self, from: data))?.displayEmail
            finish(.failure(errText, email: failureEmail))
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
