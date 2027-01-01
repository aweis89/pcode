import Combine
import Foundation

/// Global preferences, with recommendations scoped to the profile whose limits were measured.
@MainActor
final class ImplementationRouting: ObservableObject {
    static let shared = ImplementationRouting()

    /// Pcode resolves `-latest` to the newest model of the family (`resolve_latest` in
    /// `src/pcode/models.py`), so a new Opus needs no change here.
    nonisolated static let latestOpus = "claude:claude-opus-latest"
    nonisolated static let preferredWorkers = ["antigravity:gemini-4-neon", latestOpus]
    nonisolated static let defaultReserve = 20
    /// Schema version written to `implementation-routing.json`.
    nonisolated static let schemaVersion = 2
    /// Maximum age of a quota sync before Auto routing treats it as stale.
    /// Mirrored in `src/pcode/implementation_routing.py` (Python); keep in sync.
    nonisolated static let freshnessWindow: TimeInterval = 900
    /// Percentage points below `100 - reserve` required before dropping an active route.
    nonisolated static let clearReserveMargin = 5
    /// Percentage points below `UsagePace.overMargin` required before dropping an active route.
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
        var version = ImplementationRouting.schemaVersion
        var mode = "off"
        var models = ImplementationRouting.preferredWorkers
        var reserve = ImplementationRouting.defaultReserve
        var profiles: [String: Decision] = [:]

        init(
            version: Int = ImplementationRouting.schemaVersion,
            mode: String = "off",
            models: [String] = ImplementationRouting.preferredWorkers,
            reserve: Int = ImplementationRouting.defaultReserve,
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
                models = models.map { $0 == "claude:claude-opus-5-5" ? ImplementationRouting.latestOpus : $0 }
            }
            reserve = try container.decode(Int.self, forKey: .reserve)
            profiles = try container.decode([String: Decision].self, forKey: .profiles)
        }
    }

    @Published private var config: Configuration
    @Published private(set) var summary = "Off"
    @Published private(set) var saveError: String?
    private let url: URL
    private weak var usage: UsageStore?
    private var timer: AnyCancellable?

    init(directory: URL = ProfileStore.defaultConfigDirURL()) {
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
        guard mode == "auto", let provider = UsageStore.provider(forModel: model),
              let decision = config.profiles[profileID.uuidString.lowercased()],
              (0..<Self.freshnessWindow).contains(now.timeIntervalSince1970 - decision.updatedAt)
        else { return nil }
        if provider == "antigravity", decision.routes[provider] == nil {
            let name = SessionMetadataDisplay.splitModel(model).name.lowercased()
            let family = name.contains("claude") || name.contains("gpt") ? "claude" : "gemini"
            return decision.routes["antigravity:\(family)"]
        }
        return decision.routes[provider]
    }

    static func validModel(_ model: String) -> Bool {
        guard let provider = SessionMetadataDisplay.splitModel(model).provider else { return false }
        return ProfileStore.knownProviderNames.contains(provider) && ProfileStore.isValidFallbackSpec(model)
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

    func refresh(from store: UsageStore, now: Date) {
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
                        "\(UsageStore.shortName(for: provider)) → \(model)"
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
        usage: UsageStore,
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
        func pressured(_ window: UsageWindow) -> Bool {
            guard !window.hasReset(now: now) else { return false }
            let pace = window.pace(now: now)
            return window.isAtLimit || window.usedPercent >= 100 - reserve || pace == .over || pace == .wellOver
        }
        func isClearlyClear(_ window: UsageWindow) -> Bool {
            guard !window.hasReset(now: now) else { return true }
            if window.isAtLimit || window.usedPercent >= 100 - reserve - Self.clearReserveMargin {
                return false
            }
            // Same rounded pace signal `pace()` uses, so the two thresholds can't drift apart.
            if window.usedPercent >= UsagePace.minimumUsed,
               let ahead = window.pointsOverPace(now: now),
               ahead > UsagePace.overMargin - Self.clearPaceMargin {
                return false
            }
            return true
        }
        func headroom(_ window: UsageWindow) -> Double {
            let used = Double(window.usedPercent)
            return min((window.evenPacePercent(now: now) ?? 100) - used, 100 - used)
        }
        var routes: [String: String] = [:]
        var oldest = now
        for lead in UsageStore.orderedProviders {
            guard let synced = freshSync(lead), let limits = bucket.usageByProvider[lead] else { continue }
            // Antigravity's Gemini and Claude/GPT pools can be under different pressure.
            // Never decide for all sessions based on the last model shown in the title bar.
            // The `antigravity:gemini` / `antigravity:claude` claude/gpt-vs-gemini family mapping
            // is mirrored in `src/pcode/implementation_routing.py` (Python); keep in sync.
            let pools: [(key: String, windows: [UsageWindow])]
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
                    guard let provider = SessionMetadataDisplay.splitModel(model).provider,
                          provider != lead,
                          !UsageStore.isLoggedOutError(bucket.errorByProvider[provider]) else { continue }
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

/// App-wide cache of subscription quota percentages (`claude`, `openai-codex`, `antigravity`,
/// `grok`) for the title-bar usage gauge and the Plan Usage panel.
///
/// One fetch per provider serves every pane using that provider, with disk caching for
/// instant startup, recent-provider tracking for the title-bar gauge, and TTL /
/// failure backoff so multiple panes or logged-out providers never stampede.
@MainActor
final class UsageStore: ObservableObject {
    enum FetchResult: Sendable {
        case success(ProviderUsage)
        case failure(String?, email: String? = nil, manageURL: URL? = nil)
    }

    private struct PersistedCache: Codable {
        var usageByProvider: [String: ProviderUsage]
        var emailByProvider: [String: String]?
        var lastUpdatedByProvider: [String: Date]
        var lastUsedByProvider: [String: Date]
        var lastModelByProvider: [String: String]
        /// Providers hidden from the Plan Usage panel. The legacy `hiddenProviders` key meant
        /// "hidden from the title-bar pill", which is gone, so it is deliberately not read:
        /// carrying it over would empty the panel for anyone who had tidied the title bar.
        var panelHiddenProviders: Set<String>?
        var baselines: [String: UsageBaseline]?
    }

    @Published private(set) var usageByProvider: [String: ProviderUsage]
    @Published private(set) var emailByProvider: [String: String]
    @Published private(set) var loadingProviders: Set<String> = []
    @Published private(set) var errorByProvider: [String: String] = [:]
    @Published private(set) var manageURLByProvider: [String: URL] = [:]
    @Published private(set) var lastUpdatedByProvider: [String: Date]
    @Published private(set) var lastUsedByProvider: [String: Date]
    @Published private(set) var hiddenProviders: Set<String>
    /// `usageByProvider` with windows projected from local ledger spend since their last sync;
    /// only providers with a window that moved appear here.
    @Published private(set) var estimatedUsageByProvider: [String: ProviderUsage] = [:]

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
            errorByProvider: errorByProvider, manageURLByProvider: manageURLByProvider)
    }

    struct ProfileBucket {
        var projections: [String: ProviderUsage] = [:]
        var usageByProvider: [String: ProviderUsage] = [:]
        var emailByProvider: [String: String] = [:]
        var lastUpdatedByProvider: [String: Date] = [:]
        var errorByProvider: [String: String] = [:]
        var manageURLByProvider: [String: URL] = [:]
        var lastAttempt: [String: Date] = [:]
    }

    @Published private(set) var activeProfileID: UUID = Profile.defaultID
    private var bucketsByProfile: [UUID: ProfileBucket] = [:]
    private var directoryByProfile: [UUID: String] = [:]
    private var lastUsedByProviderByProfile: [UUID: [String: Date]] = [:]
    @Published private var loadingKeys: Set<String> = []

    private var lastModelByProvider: [String: String]
    private var lastAttempt: [String: Date] = [:]
    private let ttl: TimeInterval
    private let syncCooldown: TimeInterval
    private let failureBackoff: TimeInterval
    private let routingSource: @MainActor @Sendable () -> ImplementationRouting?
    private var routing: ImplementationRouting? { routingSource() }
    private let recentWindowSeconds: TimeInterval
    private let cacheDefaults: UserDefaults?
    private let cacheKey: String
    private let profileResolver: @MainActor (String) -> UUID
    private let fetcher: (String, String, UUID, @escaping @Sendable (FetchResult) -> Void) -> Void
    private let ledger: UsageLedger?
    /// Last sync per `profile|provider|group|window`, the starting point for estimates.
    private var baselines: [String: UsageBaseline] = [:]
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
        routing: @escaping @MainActor @Sendable () -> ImplementationRouting? = { nil },
        ttl: TimeInterval = 300,
        syncCooldown: TimeInterval = 60,
        failureBackoff: TimeInterval = 120,
        recentWindowDays: Int = UsageStore.defaultRecentWindowDays,
        cacheDefaults: UserDefaults? = .standard,
        cacheKey: String = UsageStore.defaultCacheKey,
        profileResolver: (@MainActor (String) -> UUID)? = nil,
        ledger: UsageLedger? = nil,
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
        routing: @escaping @MainActor @Sendable () -> ImplementationRouting? = { nil },
        ttl: TimeInterval = 300,
        syncCooldown: TimeInterval = 60,
        failureBackoff: TimeInterval = 120,
        recentWindowDays: Int = UsageStore.defaultRecentWindowDays,
        cacheDefaults: UserDefaults? = .standard,
        cacheKey: String = UsageStore.defaultCacheKey,
        profileResolver: (@MainActor (String) -> UUID)? = nil,
        ledger: UsageLedger? = nil,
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
        routing: @escaping @MainActor @Sendable () -> ImplementationRouting?,
        ttl: TimeInterval,
        syncCooldown: TimeInterval,
        failureBackoff: TimeInterval,
        recentWindowDays: Int,
        cacheDefaults: UserDefaults?,
        cacheKey: String,
        profileResolver: (@MainActor (String) -> UUID)?,
        ledger: UsageLedger?,
        resolvedFetcher: ((String, String, UUID, @escaping @Sendable (FetchResult) -> Void) -> Void)?
    ) {
        self.routingSource = routing
        self.ttl = ttl
        self.syncCooldown = syncCooldown
        self.ledger = ledger ?? (resolvedFetcher == nil ? UsageLedger(path: UsageLedger.defaultPath()) : nil)
        self.failureBackoff = failureBackoff
        self.recentWindowSeconds = TimeInterval(max(1, recentWindowDays)) * 86_400
        self.cacheDefaults = cacheDefaults
        self.cacheKey = cacheKey
        self.profileResolver = profileResolver ?? { ProfileStore.shared.profile(forProject: $0).id }
        if let resolvedFetcher {
            self.fetcher = resolvedFetcher
        } else {
            self.fetcher = Self.fetchFromCLI
        }
        let decoded = Self.loadPersistedCache(defaults: cacheDefaults, key: cacheKey)
        let initialUsage = decoded?.usageByProvider.filter { Self.supportedProviders.contains($0.key) } ?? [:]
        var initialEmails = (decoded?.emailByProvider ?? [:])
            .filter { Self.supportedProviders.contains($0.key) }
            .compactMapValues { ProviderUsage.normalizedEmail($0) }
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
            let prefix = "\(Profile.defaultID.uuidString)|"
            self.baselines = savedBaselines.filter { $0.key.hasPrefix(prefix) }
        }
    }

    static func provider(forModel model: String) -> String? {
        guard let provider = SessionMetadataDisplay.splitModel(model).provider,
              supportedProviders.contains(provider)
        else { return nil }
        return provider
    }

    nonisolated static func displayName(for provider: String) -> String {
        switch provider {
        case "claude": return "Claude Code"
        case "openai-codex": return "ChatGPT"
        case "antigravity": return "Antigravity"
        case "grok": return "Grok Build"
        default: return provider
        }
    }

    nonisolated static func shortName(for provider: String) -> String {
        switch provider {
        case "claude": return "Claude"
        case "openai-codex": return "ChatGPT"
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

    func windows(forModel model: String) -> [UsageWindow] {
        guard let provider = Self.provider(forModel: model) else { return [] }
        return windows(forProvider: provider, activeModel: model)
    }

    /// The provider's usage as displayed: projected between syncs when local spend moved it.
    func displayUsage(forProvider provider: String) -> ProviderUsage? {
        estimatedUsageByProvider[provider] ?? usageByProvider[provider]
    }

    func windows(forProvider provider: String, activeModel: String? = nil) -> [UsageWindow] {
        guard let usage = displayUsage(forProvider: provider) else { return [] }
        if let activeModel, Self.provider(forModel: activeModel) == provider {
            return usage.windows(forModel: activeModel)
        }
        return usage.windows(forModel: lastModelByProvider[provider] ?? "")
    }

    func titleBarWindows(forProvider provider: String, activeModel: String? = nil) -> [UsageWindow] {
        guard let usage = displayUsage(forProvider: provider) else { return [] }
        return usage.titleBarWindows(forModel: usageModel(forProvider: provider, activeModel: activeModel))
    }

    func usageModel(forProvider provider: String, activeModel: String?) -> String {
        if let activeModel, Self.provider(forModel: activeModel) == provider { return activeModel }
        return lastModelByProvider[provider] ?? ""
    }

    func email(forProvider provider: String) -> String? {
        ProviderUsage.normalizedEmail(emailByProvider[provider]) ?? usageByProvider[provider]?.displayEmail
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
            manageURLByProvider: manageURLByProvider,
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
        manageURLByProvider = bucket.manageURLByProvider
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
                    if usage.hasLimits || usage.manageURL != nil {
                        if !usage.hasLimits {
                            // Limits read before the provider stopped telling.
                            self.clearBaselines(profileID: requestProfileID, provider: provider)
                        }
                        let existingEmail = isCurrent
                            ? (self.usageByProvider[provider]?.displayEmail
                                ?? ProviderUsage.normalizedEmail(self.emailByProvider[provider]))
                            : (self.bucketsByProfile[requestProfileID]?.usageByProvider[provider]?.displayEmail
                                ?? ProviderUsage.normalizedEmail(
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
                            self.manageURLByProvider.removeValue(forKey: provider)
                            if requestProfileID == Profile.defaultID {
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
                            bucket.manageURLByProvider.removeValue(forKey: provider)
                            self.bucketsByProfile[requestProfileID] = bucket
                            if requestProfileID == Profile.defaultID {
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
                            if requestProfileID == Profile.defaultID {
                                self.saveCache()
                            }
                        }
                    }
                case .failure(let message, let rawEmail, let manageURL):
                    let loggedOut = Self.isLoggedOutError(message)
                    let email = ProviderUsage.normalizedEmail(rawEmail)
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
                            self.manageURLByProvider.removeValue(forKey: provider)
                            self.evictProvider(provider, ifUsedAtOrBefore: now)
                        } else if let email {
                            self.emailByProvider[provider] = email
                            if requestProfileID == Profile.defaultID {
                                self.saveCache()
                            }
                        }
                        if !loggedOut, let manageURL {
                            self.manageURLByProvider[provider] = manageURL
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
                            bucket.manageURLByProvider.removeValue(forKey: provider)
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
                        if !loggedOut, let manageURL {
                            bucket.manageURLByProvider[provider] = manageURL
                        }
                        if let message, !message.isEmpty {
                            bucket.errorByProvider[provider] = message
                        } else if bucket.usageByProvider[provider] == nil {
                            bucket.errorByProvider[provider] = "Unavailable"
                        }
                        self.bucketsByProfile[requestProfileID] = bucket
                        if (loggedOut || accountChanged || email != nil) && requestProfileID == Profile.defaultID {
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
    nonisolated static func estimateWindowStart(_ window: UsageWindow, now: Double) -> Double? {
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
    /// `ProviderUsage.windows(forModel:)`.
    private static func usesGroups(_ usage: ProviderUsage) -> Bool {
        usage.provider == "antigravity" && !(usage.groups ?? []).isEmpty
    }

    /// Remember each window's percentage and ledger cost at this sync.
    private func recordBaselines(for usage: ProviderUsage, profileID: UUID, now: Date) {
        guard let ledger else { return }
        let connection = ledger.open()
        if connection == nil && FileManager.default.fileExists(atPath: ledger.path) {
            // The ledger exists but could not be opened; avoid recording a bogus zero cost.
            return
        }
        let nowTS = now.timeIntervalSince1970
        let tracked: [(group: String?, window: UsageWindow)] = Self.usesGroups(usage)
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
        var estimated: [String: ProviderUsage] = [:]
        var needsSync: [String] = []

        for provider in Self.orderedProviders {
            guard let usage = usageByProvider[provider] else { continue }
            var drifted = false
            func project(_ window: UsageWindow, group: String?) -> UsageWindow {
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

            let projected: ProviderUsage
            if Self.usesGroups(usage), let groups = usage.groups {
                let projectedGroups = groups.map { group in
                    UsageGroup(name: group.name, windows: group.windows.map { project($0, group: group.name) })
                }
                projected = ProviderUsage(
                    provider: provider,
                    windows: usage.windows.isEmpty ? [] : projectedGroups[0].windows,
                    groups: projectedGroups,
                    email: usage.email)
            } else {
                projected = ProviderUsage(
                    provider: provider,
                    windows: usage.windows.map { project($0, group: nil) },
                    groups: usage.groups,
                    email: usage.email,
                    manageURL: usage.manageURL,
                    manageHint: usage.manageHint)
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
        let defaultUsage: [String: ProviderUsage]
        let defaultEmails: [String: String]
        let defaultUpdated: [String: Date]
        if activeProfileID == Profile.defaultID {
            defaultUsage = usageByProvider
            defaultEmails = emailByProvider
            defaultUpdated = lastUpdatedByProvider
        } else {
            let bucket = bucketsByProfile[Profile.defaultID]
            defaultUsage = bucket?.usageByProvider ?? [:]
            defaultEmails = bucket?.emailByProvider ?? [:]
            defaultUpdated = bucket?.lastUpdatedByProvider ?? [:]
        }
        let defaultPrefix = "\(Profile.defaultID.uuidString)|"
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
            WorkspaceMode.awaitLoginShellCache(timeout: 2.0)
            let launch = WorkspaceMode.launchConfig(args, directory: dir)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", "exec \(launch.command)"]
            proc.currentDirectoryURL = URL(fileURLWithPath: dir)
            var env = ProcessInfo.processInfo.environment.filter { key, _ in
                !ProfileStore.credentialEnvKeys.contains(key)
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
               let decoded = try? JSONDecoder().decode(ProviderUsage.self, from: result.stdout) {
                completion(.success(decoded))
                return
            }
            let errText = CLIOutput(
                stdout: "",
                stderr: String(decoding: result.stderr, as: UTF8.self),
                status: result.exitCode).errorMessage
            let failurePayload = try? JSONDecoder().decode(ProviderUsage.self, from: result.stdout)
            completion(.failure(errText, email: failurePayload?.displayEmail, manageURL: failurePayload?.manageURL))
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
