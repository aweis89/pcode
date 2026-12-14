import Foundation
import WebKit

// Built-in WebKit ad/tracker blocking for the embedded browser.
// A curated set of third-party ad/tracker rules is compiled once asynchronously
// into `WKContentRuleListStore` (keyed by identifier + version) and attached to
// each tab's `WKUserContentController` when blocking is active for that tab.
// Loopback / localhost pages are never blocked.

// MARK: - Settings Model

/// Content-blocking preferences persisted inside `PCodeBrowserSettings`.
struct PCodeBrowserContentBlocking: Codable, Equatable, Sendable {
    /// Global switch for ad/tracker blocking (default on).
    var enabled: Bool = true
    /// Normalized host entries where blocking is disabled (each covers its subdomains,
    /// except bare IP literals and bare shared-hosting suffixes which match exactly).
    var allowlistedHosts: [String] = []

    init(enabled: Bool = true, allowlistedHosts: [String] = []) {
        self.enabled = enabled
        self.allowlistedHosts = allowlistedHosts
        normalize()
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        allowlistedHosts = try container.decodeIfPresent([String].self, forKey: .allowlistedHosts) ?? []
        normalize()
    }

    /// Normalizes and deduplicates `allowlistedHosts`, dropping unusable or loopback entries.
    mutating func normalize() {
        var seen: Set<String> = []
        var cleaned: [String] = []
        for raw in allowlistedHosts {
            guard let host = Self.normalizedSiteHost(raw) else { continue }
            if seen.insert(host).inserted {
                cleaned.append(host)
            }
        }
        allowlistedHosts = cleaned
    }

    /// True for loopback hosts (`localhost`, `*.localhost`, `127.0.0.0/8`, `::1`,
    /// `0:0:0:0:0:0:0:1`, and IPv4-mapped `::ffff:127.x.y.z`).
    static func isLoopbackHost(_ host: String?) -> Bool {
        guard let raw = host else { return false }
        let normalized = PCodeBrowserTrust.normalizedHost(raw)
        guard !normalized.isEmpty else { return false }
        if normalized == "localhost" || normalized.hasSuffix(".localhost") {
            return true
        }
        if normalized == "::1" || normalized == "0:0:0:0:0:0:0:1" {
            return true
        }
        if isLoopbackIPv4(normalized) {
            return true
        }
        if normalized.hasPrefix("::ffff:") {
            let mapped = String(normalized.dropFirst("::ffff:".count))
            return isLoopbackIPv4(mapped) || isLoopbackMappedIPv6Hex(mapped)
        }
        return false
    }

    /// Matches canonicalized IPv4-mapped IPv6 loopback in `127.0.0.0/8` (`7f00:0` .. `7fff:ffff`,
    /// e.g. WebKit's canonicalization of `[::ffff:127.0.0.1]` to `[::ffff:7f00:1]`).
    private static func isLoopbackMappedIPv6Hex(_ tail: String) -> Bool {
        let parts = tail.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0].count == 4,
              parts[0].hasPrefix("7f"),
              (1...4).contains(parts[1].count),
              parts[0].allSatisfy(\.isHexDigit),
              parts[1].allSatisfy(\.isHexDigit)
        else { return false }
        return true
    }

    private static func isLoopbackIPv4(_ host: String) -> Bool {
        guard PCodeBrowserAddressBar.isIPv4(host) else { return false }
        return host.hasPrefix("127.")
    }

    /// True if `url` (resolving `blob:` origins) points to a loopback host.
    static func isLoopbackURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        let resolved = PCodeBrowserTrust.trustURL(for: url)
        return isLoopbackHost(resolved.host)
    }

    /// Normalizes a site host for the per-site allowlist. Strips scheme, path, query,
    /// fragment, user info, port, IPv6 brackets, leading `*.`, trailing dots, and leading
    /// `www.` (when the remainder is still a usable non-suffix host). Returns nil for
    /// invalid input, registry public suffixes, and loopback hosts (which are never blocked).
    static func normalizedSiteHost(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let range = text.range(of: "://") { text = String(text[range.upperBound...]) }
        if let end = text.firstIndex(where: { "/?#".contains($0) }) { text = String(text[..<end]) }
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            text = String(text[text.index(after: text.startIndex)..<close])
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            let port = text[text.index(after: colon)...]
            guard !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            text = String(text[..<colon])
        }
        while text.hasPrefix("*.") { text.removeFirst(2) }
        while text.hasSuffix(".") { text.removeLast() }
        guard !text.isEmpty, !text.hasPrefix("."), !text.contains(where: \.isWhitespace),
              !text.contains(".."), !text.contains("*"), text.allSatisfy(\.isASCII)
        else { return nil }
        guard text.contains(".") || text.contains(":") else { return nil }
        guard !isLoopbackHost(text) else { return nil }
        guard !PCodeDomainSuffix.isRegistryPublicSuffix(text) else { return nil }
        if text.hasPrefix("www.") {
            let stripped = String(text.dropFirst(4))
            if stripped.contains("."),
               !PCodeDomainSuffix.isRegistryPublicSuffix(stripped),
               !PCodeDomainSuffix.isSharedHostingSuffix(stripped)
            {
                text = stripped
            }
        }
        return text
    }

    /// The toggleable site host for `url`, or nil if `url` isn't an http(s) non-loopback page.
    static func siteHost(for url: URL?) -> String? {
        guard let url else { return nil }
        let resolved = PCodeBrowserTrust.trustURL(for: url)
        guard let scheme = resolved.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        guard let host = resolved.host, !isLoopbackHost(host) else { return nil }
        return normalizedSiteHost(host)
    }

    /// True if `host` matches allowlist `entry` (exact match, or subdomain match for non-IP,
    /// non-shared-hosting entries).
    static func host(_ host: String, matches entry: String) -> Bool {
        let normalizedHost = PCodeBrowserTrust.normalizedHost(host)
        guard !normalizedHost.isEmpty, let normalizedEntry = normalizedSiteHost(entry) else { return false }
        if normalizedHost == normalizedEntry { return true }
        if PCodeBrowserTrust.isIPLiteral(normalizedEntry) { return false }
        if PCodeDomainSuffix.isSharedHostingSuffix(normalizedEntry) { return false }
        return normalizedHost.hasSuffix("." + normalizedEntry)
    }

    /// The first allowlist entry matching `host`, or nil if not allowlisted.
    func matchingAllowlistEntry(forHost host: String?) -> String? {
        guard let host else { return nil }
        return allowlistedHosts.first { Self.host(host, matches: $0) }
    }

    /// True if `host` is covered by the per-site allowlist.
    func isAllowlisted(host: String?) -> Bool {
        matchingAllowlistEntry(forHost: host) != nil
    }

    /// True if `url` is covered by the per-site allowlist.
    func isAllowlisted(url: URL?) -> Bool {
        guard let url else { return false }
        let resolved = PCodeBrowserTrust.trustURL(for: url)
        guard let scheme = resolved.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        return isAllowlisted(host: resolved.host)
    }

    /// Whether the content-blocker rule list should be attached for a tab showing `url`.
    /// Blank / `about:` tabs keep the rule list attached while enabled so the first navigation
    /// is protected from its earliest subresource request; loopback and allowlisted sites never
    /// have blocking attached.
    func shouldBlock(url: URL?) -> Bool {
        guard enabled else { return false }
        guard let url else { return true }
        let resolved = PCodeBrowserTrust.trustURL(for: url)
        guard let scheme = resolved.scheme?.lowercased() else { return true }
        if scheme == "about" { return true }
        guard scheme == "http" || scheme == "https" else { return false }
        if Self.isLoopbackHost(resolved.host) { return false }
        return !isAllowlisted(host: resolved.host)
    }
}

// MARK: - Rule Compiler & Cache

/// Compiles and caches the bundled WebKit `WKContentRuleList` asynchronously off the critical
/// path, and notifies tabs created before compilation finishes so they attach it once ready.
@MainActor
final class PCodeBrowserContentBlocker {
    static let shared = PCodeBrowserContentBlocker()
    nonisolated static let identifierPrefix = "com.pcode.browser.content-blocker"
    nonisolated static let rulesVersion = 1
    nonisolated static var defaultIdentifier: String { "\(identifierPrefix).v\(rulesVersion)" }

    private struct Registration {
        let id: ObjectIdentifier
        weak var owner: AnyObject?
        let onReady: @MainActor (WKContentRuleList) -> Void
    }

    private let ruleListStore: WKContentRuleListStore
    let identifier: String
    private let cleanupPrefix: String?
    private let rulesJSONProvider: @Sendable () -> String

    /// The compiled rule list once ready; nil until lookup/compilation completes.
    private(set) var compiledRuleList: WKContentRuleList?
    /// Number of times this instance compiled rules (exposed for cache tests).
    private(set) var compileCount = 0

    private struct ReadyWaiter {
        let id: UUID
        let resume: @MainActor (WKContentRuleList?) -> Void
    }

    private var loadTask: Task<WKContentRuleList?, Never>?
    private var registrations: [Registration] = []
    private var readyWaiters: [ReadyWaiter] = []

    /// True while rule lookup or compilation is currently in flight.
    var isLoading: Bool { loadTask != nil }

    init(
        store: WKContentRuleListStore? = nil,
        identifier: String = PCodeBrowserContentBlocker.defaultIdentifier,
        cleanupPrefix: String? = PCodeBrowserContentBlocker.identifierPrefix + ".v",
        rulesJSONProvider: @escaping @Sendable () -> String = { PCodeBrowserContentBlockingRules.json }
    ) {
        self.ruleListStore = store ?? .default()
        self.identifier = identifier
        self.cleanupPrefix = cleanupPrefix
        self.rulesJSONProvider = rulesJSONProvider
    }

    /// Registers `owner` to receive the compiled rule list. If already compiled, `onReady`
    /// runs synchronously; otherwise compilation starts asynchronously and `onReady` runs
    /// once it finishes (if `owner` is still alive).
    func register(owner: AnyObject, onReady: @escaping @MainActor (WKContentRuleList) -> Void) {
        let ownerID = ObjectIdentifier(owner)
        registrations.removeAll { $0.owner == nil || $0.id == ownerID }
        if let list = compiledRuleList {
            onReady(list)
            return
        }
        registrations.append(Registration(id: ownerID, owner: owner, onReady: onReady))
        prepareIfNeeded()
    }

    /// Removes any pending ready callback for `owner`.
    func unregister(owner: AnyObject) {
        let ownerID = ObjectIdentifier(owner)
        registrations.removeAll { $0.owner == nil || $0.id == ownerID }
    }

    /// Starts asynchronous lookup/compilation if not already compiled or in flight.
    func prepareIfNeeded() {
        guard compiledRuleList == nil, loadTask == nil else { return }
        _ = startLoadTask()
    }

    /// Looks up the cached compiled list by `identifier`, compiling and caching it on a miss.
    /// Concurrent callers share a single in-flight task.
    @discardableResult
    func loadRuleList() async -> WKContentRuleList? {
        if let existing = compiledRuleList {
            return existing
        }
        if let inFlight = loadTask {
            return await inFlight.value
        }
        return await startLoadTask().value
    }

    /// Waits up to `timeout` seconds for the compiled rule list to become ready, without
    /// cancelling the underlying load task if the timeout expires (M5). Respects task cancellation.
    @discardableResult
    func waitUntilReady(timeout: TimeInterval = 1.0) async -> WKContentRuleList? {
        if let existing = compiledRuleList {
            return existing
        }
        prepareIfNeeded()
        guard loadTask != nil, timeout > 0 else { return compiledRuleList }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<WKContentRuleList?, Never>) in
                if let existing = self.compiledRuleList {
                    continuation.resume(returning: existing)
                    return
                }
                if Task.isCancelled || self.loadTask == nil {
                    continuation.resume(returning: self.compiledRuleList)
                    return
                }
                var resumed = false
                var timeoutTask: Task<Void, Never>?
                let finish: @MainActor (WKContentRuleList?) -> Void = { [weak self] list in
                    guard !resumed else { return }
                    resumed = true
                    timeoutTask?.cancel()
                    timeoutTask = nil
                    self?.readyWaiters.removeAll { $0.id == waiterID }
                    continuation.resume(returning: list)
                }
                self.readyWaiters.append(ReadyWaiter(id: waiterID, resume: finish))
                timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    finish(self?.compiledRuleList)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self,
                      let index = self.readyWaiters.firstIndex(where: { $0.id == waiterID })
                else { return }
                let waiter = self.readyWaiters.remove(at: index)
                waiter.resume(self.compiledRuleList)
            }
        }
    }

    private func startLoadTask() -> Task<WKContentRuleList?, Never> {
        let store = ruleListStore
        let identifier = self.identifier
        let cleanupPrefix = self.cleanupPrefix
        let provider = self.rulesJSONProvider

        let task = Task<WKContentRuleList?, Never> { @MainActor [weak self] in
            // 1. Fast path: reuse the previously compiled bytecode cached in WKContentRuleListStore.
            if let cached = await Self.lookUp(in: store, identifier: identifier) {
                self?.finishLoading(cached)
                return cached
            }

            // 2. Miss (first launch or bumped rulesVersion): serialize JSON off the main actor,
            //    then hand it to WebKit's asynchronous compiler.
            let json = await Task.detached(priority: .utility) { provider() }.value
            do {
                let compiled = try await Self.compile(in: store, identifier: identifier, json: json)
                self?.compileCount += 1
                self?.finishLoading(compiled)
                if let cleanupPrefix {
                    await Self.pruneOldVersions(in: store, prefix: cleanupPrefix, keeping: identifier)
                }
                return compiled
            } catch {
                NSLog("PCodeBrowserContentBlocker: failed to compile %@: %@", identifier, "\(error)")
                self?.finishLoadingFailed()
                return nil
            }
        }
        loadTask = task
        return task
    }

    private func finishLoading(_ ruleList: WKContentRuleList) {
        compiledRuleList = ruleList
        loadTask = nil
        let pending = registrations
        registrations.removeAll()
        for entry in pending where entry.owner != nil {
            entry.onReady(ruleList)
        }
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(ruleList)
        }
    }

    private func finishLoadingFailed() {
        loadTask = nil
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(nil)
        }
    }

    static func lookUp(in store: WKContentRuleListStore, identifier: String) async -> WKContentRuleList? {
        await withCheckedContinuation { continuation in
            store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in
                continuation.resume(returning: list)
            }
        }
    }

    static func compile(
        in store: WKContentRuleListStore,
        identifier: String,
        json: String
    ) async throws -> WKContentRuleList {
        try await withCheckedThrowingContinuation { continuation in
            store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, error in
                if let list {
                    continuation.resume(returning: list)
                } else {
                    continuation.resume(
                        throwing: error ?? NSError(
                            domain: "PCodeBrowserContentBlocker",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Rule compilation returned nil without error"]
                        )
                    )
                }
            }
        }
    }

    private static func pruneOldVersions(
        in store: WKContentRuleListStore,
        prefix: String,
        keeping currentIdentifier: String
    ) async {
        let identifiers: [String] = await withCheckedContinuation { continuation in
            store.getAvailableContentRuleListIdentifiers { ids in
                continuation.resume(returning: ids ?? [])
            }
        }
        for id in identifiers where id.hasPrefix(prefix) && id != currentIdentifier {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                store.removeContentRuleList(forIdentifier: id) { _ in
                    continuation.resume()
                }
            }
        }
    }
}

// MARK: - Bundled Rule List

/// Curated WebKit content-blocker rules for high-volume third-party ad networks, tracking
/// pixels, analytics/session-replay scripts, and ad exchanges. All domain rules require
/// `load-type: ["third-party"]` so visiting a domain directly still works, and trailing
/// `ignore-previous-rules` entries guarantee loopback/localhost traffic is never blocked.
enum PCodeBrowserContentBlockingRules {
    struct Rule: Encodable {
        let trigger: Trigger
        let action: Action
    }

    struct Trigger: Encodable {
        let urlFilter: String
        let loadType: [String]?
        let resourceType: [String]?
        let ifDomain: [String]?
        let ifTopURL: [String]?

        enum CodingKeys: String, CodingKey {
            case urlFilter = "url-filter"
            case loadType = "load-type"
            case resourceType = "resource-type"
            case ifDomain = "if-domain"
            case ifTopURL = "if-top-url"
        }

        init(
            urlFilter: String,
            loadType: [String]? = nil,
            resourceType: [String]? = nil,
            ifDomain: [String]? = nil,
            ifTopURL: [String]? = nil
        ) {
            self.urlFilter = urlFilter
            self.loadType = loadType
            self.resourceType = resourceType
            self.ifDomain = ifDomain
            self.ifTopURL = ifTopURL
        }
    }

    struct Action: Encodable {
        let type: String

        static let block = Action(type: "block")
        static let ignorePreviousRules = Action(type: "ignore-previous-rules")
    }

    /// High-value third-party ad, tracker, analytics, and session-replay domains.
    /// Deliberately excludes CDNs, auth/SSO providers, payment gateways, CAPTCHA services,
    /// consent managers, font hosts, and video players to avoid breaking legitimate sites.
    static let thirdPartyDomains: [String] = [
        // Google Ads, DoubleClick & Analytics
        "doubleclick.net",
        "googlesyndication.com",
        "googleadservices.com",
        "google-analytics.com",
        "analytics.google.com",
        "googletagmanager.com",
        "googletagservices.com",
        "adservice.google.com",
        "ads.google.com",
        "2mdn.net",
        "dartsearch.net",
        "googleoptimize.com",
        "app-measurement.com",
        "crashlytics.com",

        // Social pixels & ad networks (Meta, X/Twitter, LinkedIn, TikTok, Pinterest, Snap, Reddit, Microsoft, Yahoo)
        "pixel.facebook.com",
        "an.facebook.com",
        "ads-twitter.com",
        "ads-api.twitter.com",
        "analytics.twitter.com",
        "ads.linkedin.com",
        "snap.licdn.com",
        "analytics.tiktok.com",
        "ads.tiktok.com",
        "business-api.tiktok.com",
        "ct.pinterest.com",
        "ads.pinterest.com",
        "trk.pinterest.com",
        "sc-static.net",
        "tr.snapchat.com",
        "ads.reddit.com",
        "events.reddit.com",
        "events.redditmedia.com",
        "alb.reddit.com",
        "bat.bing.com",
        "clarity.ms",
        "ads.yahoo.com",
        "analytics.yahoo.com",
        "ads.yap.yahoo.com",
        "advertising.com",
        "oath.com",
        "verizonmedia.com",

        // Major ad exchanges, SSPs, DSPs & header bidding
        "adnxs.com",
        "adnxs-simple.com",
        "rubiconproject.com",
        "pubmatic.com",
        "openx.net",
        "openx.com",
        "casalemedia.com",
        "indexww.com",
        "criteo.com",
        "criteo.net",
        "amazon-adsystem.com",
        "aaxads.com",
        "assoc-amazon.com",
        "adsrvr.org",
        "thetradedesk.com",
        "bidswitch.net",
        "smartadserver.com",
        "sascdn.com",
        "sharethrough.com",
        "triplelift.com",
        "3lift.com",
        "yieldmo.com",
        "sovrn.com",
        "lijit.com",
        "spotxchange.com",
        "spotx.tv",
        "teads.tv",
        "gumgum.com",
        "kargo.com",
        "mediavine.com",
        "adthrive.com",
        "raptive.com",
        "ezoic.net",
        "ezojs.com",
        "freestar.com",
        "freestar.io",
        "playwire.com",
        "intergient.com",
        "nitropay.com",
        "snigelweb.com",
        "adpushup.com",
        "setupad.com",
        "buysellads.com",
        "bsa.io",
        "carbonads.com",
        "carbonads.net",
        "proper.io",
        "media.net",
        "contextweb.com",
        "pulsepoint.com",
        "rhythmone.com",
        "sonobi.com",
        "undertone.com",
        "conversantmedia.com",
        "fastclick.net",
        "valueclick.net",
        "adform.net",
        "adform.com",
        "adroll.com",
        "nextroll.com",
        "quantserve.com",
        "quantcount.com",
        "turn.com",
        "mathtag.com",
        "mediamath.com",
        "rlcdn.com",
        "liveramp.com",
        "pippio.com",
        "demdex.net",
        "omtrdc.net",
        "2o7.net",
        "everesttech.net",
        "everestjs.net",
        "bluekai.com",
        "bkrtx.com",
        "addthis.com",
        "addthisedge.com",
        "sharethis.com",
        "krxd.net",
        "exelator.com",
        "eyeota.net",
        "lotame.com",
        "crwdcntrl.net",
        "tapad.com",
        "agkn.com",
        "neustar.biz",
        "oracleinfinity.io",
        "maxymiser.net",
        "responsys.net",
        "eloqua.com",
        "en25.com",
        "munchkin.marketo.net",
        "mktoresp.com",
        "pi.pardot.com",
        "hs-analytics.net",
        "hs-banner.com",
        "hsadspixel.net",
        "hsleadflows.net",
        "track.hubspot.com",

        // Native ads & content recommendation widgets
        "taboola.com",
        "taboolasyndication.com",
        "outbrain.com",
        "outbrainimg.com",
        "revcontent.com",
        "mgid.com",
        "zemanta.com",
        "nativo.com",
        "ntv.io",
        "dianomi.com",
        "connatix.com",
        "primis.tech",
        "sekindo.com",
        "anyclip.com",
        "ex.co",
        "playbuzz.com",
        "polarcdn.com",
        "mediavoice.com",
        "shareaholic.com",
        "zergnet.com",
        "content.ad",
        "adblade.com",
        "ligatus.com",
        "plista.com",

        // Analytics, measurement, heatmaps & session replay
        "scorecardresearch.com",
        "comscore.com",
        "imrworldwide.com",
        "nielsen.com",
        "exelate.com",
        "chartbeat.com",
        "chartbeat.net",
        "parsely.com",
        "hotjar.com",
        "hotjar.io",
        "fullstory.com",
        "mouseflow.com",
        "crazyegg.com",
        "luckyorange.com",
        "luckyorange.net",
        "inspectlet.com",
        "smartlook.com",
        "logrocket.com",
        "lr-ingest.io",
        "lr-in.com",
        "heap.io",
        "heapanalytics.com",
        "mixpanel.com",
        "mxpnl.com",
        "amplitude.com",
        "segment.io",
        "cdn.segment.com",
        "kissmetrics.com",
        "kissmetrics.io",
        "woopra.com",
        "pendo.io",
        "appcues.com",
        "walkme.com",
        "optimizely.com",
        "vwo.com",
        "visualwebsiteoptimizer.com",
        "abtasty.com",
        "kameleoon.eu",
        "kameleoon.com",
        "dynamicyield.com",
        "monetate.net",
        "evergage.com",
        "quantummetric.com",
        "contentsquare.net",
        "decibelinsight.net",
        "clicktale.net",
        "glassboxdigital.io",
        "nr-data.net",
        "js-agent.newrelic.com",
        "browser-intake-datadoghq.com",
        "browser-intake-us5-datadoghq.com",
        "browser-intake-eu-datadoghq.com",
        "ruxit.com",
        "go-mpulse.net",
        "mpstat.us",
        "rum-static.pingdom.net",
        "lux.speedcurve.com",
        "static.cloudflareinsights.com",
        "mc.yandex.ru",
        "metrika.yandex.ru",
        "an.yandex.ru",
        "hm.baidu.com",
        "pos.baidu.com",
        "cpro.baidu.com",
        "statcounter.com",
        "histats.com",
        "sitemeter.com",
        "clicky.com",
        "getclicky.com",
        "gaug.es",
        "gosquared.com",
        "plausible.io",
        "usefathom.com",
        "simpleanalyticscdn.com",
        "us.i.posthog.com",
        "eu.i.posthog.com",
        "pixel.wp.com",
        "stats.wp.com",

        // Ad verification, viewability & fraud measurement
        "doubleverify.com",
        "moatads.com",
        "moatpixel.com",
        "adsafeprotected.com",
        "iasds01.com",
        "integralads.com",
        "pixalate.com",
        "confiant-integrations.net",
        "geoedge.be",
        "brandmetrics.com",
        "meetrics.net",
        "adlightning.com",

        // Attribution, affiliate, retargeting & marketing popups
        "branch.io",
        "adjust.com",
        "appsflyer.com",
        "kochava.com",
        "singular.net",
        "tenjin.io",
        "impactradius-event.com",
        "ojrq.net",
        "skimresources.com",
        "skimlinks.com",
        "viglink.com",
        "narrativ.com",
        "howl.me",
        "linksynergy.com",
        "awin1.com",
        "dwin1.com",
        "anrdoezrs.net",
        "dpbolvw.net",
        "jdoqocy.com",
        "kqzyfj.com",
        "tkqlhce.com",
        "emjcd.com",
        "shareasale.com",
        "avantlink.com",
        "pepperjamnetwork.com",
        "partnerize.com",
        "bounceexchange.com",
        "bouncex.net",
        "wunderkind.co",
        "static-tracking.klaviyo.com",
        "trk.klaviyomail.com",
        "attentivemobile.com",
        "attn.tv",
        "listrak.com",
        "listrakbi.com",
        "bronto.com",
        "sailthru.com",
        "sail-horizon.com",
        "bluecore.com",
        "onesignal.com",
        "pushwoosh.com",
        "urbanairship.com",
        "clevertap.com",
        "wzrkt.com",
        "moengage.com",
        "webengage.com",
        "leanplum.com",
        "localytics.com",
        "flurry.com",
        "swrve.com",
        "track.customer.io",
        "getdrip.com",
        "omnisend.com",
        "privy.com",
        "optinmonster.com",
        "omappapi.com",
        "justuno.com",
        "sumo.com",
        "sumome.com",
        "hellobar.com",
        "sleeknote.com",
        "wisepops.com",
        "poptin.com",
        "siteintercept.qualtrics.com",
        "medallia.com",
        "kampyle.com",
        "usabilla.com",
        "foresee.com",
        "opinionlab.com",

        // ID graphs, cookie syncing, tag managers & programmatic long-tail
        "id5-sync.com",
        "tags.tiqcdn.com",
        "tealiumiq.com",
        "ensighten.com",
        "adobedtm.com",
        "permutive.com",
        "permutive.app",
        "liadm.com",
        "liveintent.com",
        "intentiq.com",
        "sharedid.org",
        "33across.com",
        "adition.com",
        "adsymptotic.com",
        "alcmpn.com",
        "amgdgt.com",
        "amobee.com",
        "apester.com",
        "bidr.io",
        "beeswax.com",
        "bttrack.com",
        "bidtellect.com",
        "btloader.com",
        "celtra.com",
        "chango.com",
        "clickagy.com",
        "clinch.co",
        "cogocast.net",
        "connexity.net",
        "crsspxl.com",
        "ctnsnet.com",
        "deepintent.com",
        "dotomi.com",
        "dtscout.com",
        "emxdgt.com",
        "eqads.com",
        "flashtalking.com",
        "serving-sys.com",
        "sizmek.com",
        "fwmrm.net",
        "innovid.com",
        "extremereach.io",
        "springserve.com",
        "lkqd.net",
        "tremorhub.com",
        "unrulymedia.com",
        "videoamp.com",
        "vidoomy.com",
        "vi.ai",
        "vungle.com",
        "unityads.unity3d.com",
        "applovin.com",
        "ironsrc.com",
        "chartboost.com",
        "inmobi.com",
        "mopub.com",
        "smaato.net",
        "verve.com",
        "fyber.com",
        "tapjoy.com",
        "adcolony.com",
        "liftoff.io",
        "moloco.com",
        "mintegral.com",
        "pangle-global.com",
        "startappservice.com",
        "zedo.com",
        "propellerads.com",
        "popads.net",
        "popcash.net",
        "adsterra.com",
        "exoclick.com",
        "trafficjunky.net",
        "juicyads.com",
        "hilltopads.net",
        "clickadu.com",
        "richpush.co",
        "admaven.com",
        "monetag.com",
        "infolinks.com",
        "chitika.net",
        "vibrantmedia.com",
        "intellitxt.com",
        "kontera.com",
        "yldbt.com",
        "yieldlab.net",
        "stroeer.de",
        "adscale.de",
        "meetrics.de",
        "weborama.fr",
        "weborama.com",
        "smartclip.net",
        "improvedigital.com",
        "360yield.com",
        "adspirit.de",
        "plugrush.com",
        "reklamstore.com",
        "admixer.net",
        "adfox.ru",
        "adriver.ru",
        "begun.ru",
        "rutarget.ru",
        "top-fwz1.mail.ru",
        "ad.mail.ru",
        "tns-counter.ru",
        "counter.rambler.ru",
        "thrtle.com",
        "ml314.com",
        "mookie1.com",
        "rfihub.com",
        "rfihub.net",
        "simpli.fi",
        "ads.stickyadstv.com",
        "freewheel.tv",
        "adswizz.com",
        "tritondigital.com",
        "podscribe.com",
        "podsights.com",
        "chartable.com",
        "claritas.com",
        "adentifi.com",
        "adgrx.com",
        "adhigh.net",
        "adkernel.com",
        "admanmedia.com",
        "admedo.com",
        "adnuntius.com",
        "adocean.pl",
        "adotmob.com",
        "adrecover.com",
        "adsniper.ru",
        "adtarget.com.tr",
        "adtelligent.com",
        "adtrue.com",
        "adup-tech.com",
        "advangelists.com",
        "adverline.com",
        "advolution.de",
        "adxpose.com",
        "adyoulike.com",
        "affec.tv",
        "alexametrics.com",
        "atdmt.com",
        "atemda.com",
        "audienceproject.com",
        "audrte.com",
        "avocet.io",
        "bannerflow.com",
        "bannersnack.com",
        "barilliance.com",
        "betrad.com",
        "events.mapbox.com",
    ]

    /// Path-specific third-party tracker rules for multi-purpose domains where blocking the
    /// whole domain would break legitimate content or logins.
    static let thirdPartyPathFilters: [String] = [
        // Meta / Facebook pixel endpoints
        "^https?://([^/?#]*\\.)?facebook\\.com/tr[/?#]",
        "^https?://([^/?#]*\\.)?facebook\\.com/tr$",
        "^https?://([^/?#]*\\.)?facebook\\.net/[^/?#]*/fbevents\\.js",
        // Google ad/measurement paths on google.com
        "^https?://([^/?#]*\\.)?google\\.com/pagead/",
        "^https?://([^/?#]*\\.)?google\\.com/ads/",
        "^https?://([^/?#]*\\.)?google\\.com/ccm/collect",
        // LinkedIn / X / Bing / Reddit tracking pixels on main domains
        "^https?://([^/?#]*\\.)?linkedin\\.com/px/",
        "^https?://([^/?#]*\\.)?twitter\\.com/i/adsct",
        "^https?://([^/?#]*\\.)?t\\.co/i/adsct",
        "^https?://([^/?#]*\\.)?bing\\.com/action/",
    ]

    /// Builds the structured WebKit content-blocker rule list.
    static func buildRules() -> [Rule] {
        var seen: Set<String> = []
        var rules: [Rule] = []
        rules.reserveCapacity(thirdPartyDomains.count + thirdPartyPathFilters.count + 7)

        for rawDomain in thirdPartyDomains {
            let domain = rawDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !domain.isEmpty, seen.insert(domain).inserted else { continue }
            let escaped = domain.replacingOccurrences(of: ".", with: "\\.")
            rules.append(
                Rule(
                    trigger: Trigger(
                        urlFilter: "^https?://([^/?#]*\\.)?\(escaped)[:/?#]",
                        loadType: ["third-party"]
                    ),
                    action: .block
                )
            )
        }

        for filter in thirdPartyPathFilters {
            rules.append(
                Rule(
                    trigger: Trigger(
                        urlFilter: filter,
                        loadType: ["third-party"]
                    ),
                    action: .block
                )
            )
        }

        // Loopback / localhost safeguard: never block requests targeting loopback hosts or
        // originating from loopback pages.
        let loopbackTargetFilters = [
            "^https?://localhost[:/?#]",
            "^https?://[^/?#]+\\.localhost[:/?#]",
            "^https?://127\\.[0-9]+\\.[0-9]+\\.[0-9]+[:/?#]",
            "^https?://\\[::1\\][:/?#]",
            "^https?://\\[::ffff:127\\.[0-9]+\\.[0-9]+\\.[0-9]+\\][:/?#]",
            "^https?://\\[::ffff:7f[0-9a-f][0-9a-f]:[0-9a-f]+\\][:/?#]",
        ]
        for filter in loopbackTargetFilters {
            rules.append(
                Rule(
                    trigger: Trigger(urlFilter: filter),
                    action: .ignorePreviousRules
                )
            )
        }
        rules.append(
            Rule(
                trigger: Trigger(
                    urlFilter: ".*",
                    ifDomain: ["localhost", "*.localhost", "127.0.0.1"]
                ),
                action: .ignorePreviousRules
            )
        )
        rules.append(
            Rule(
                trigger: Trigger(
                    urlFilter: ".*",
                    ifTopURL: [
                        "^https?://127\\.[0-9]+\\.[0-9]+\\.[0-9]+[:/?#]",
                        "^https?://\\[::1\\][:/?#]",
                        "^https?://\\[::ffff:127\\.[0-9]+\\.[0-9]+\\.[0-9]+\\][:/?#]",
                        "^https?://\\[::ffff:7f[0-9a-f][0-9a-f]:[0-9a-f]+\\][:/?#]",
                    ]
                ),
                action: .ignorePreviousRules
            )
        )

        return rules
    }

    /// JSON representation of the bundled WebKit content-blocker rule list.
    static let json: String = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(buildRules()),
              let text = String(data: data, encoding: .utf8)
        else {
            return "[]"
        }
        return text
    }()
}
