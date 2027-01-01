import Foundation
import SQLite3
import Testing
@testable import Pcode

/// Projecting quota windows from the local usage ledger between real syncs.
struct UsageEstimateTests {
    @Test func antigravityClaudeGPTMatchesSharedAndSeparateGroups() {
        let groups = ["Gemini", "Claude / GPT", "Claude", "gpt-5", "Other"].map {
            UsageGroup(name: $0, windows: [])
        }
        #expect(groups.filter(\.isClaudeOrGPT).map(\.name) == ["Claude / GPT", "Claude", "gpt-5"])
    }

    @Test func remainingBudgetUsesWindowUnitsAndProjectedUsage() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let weekly = UsageWindow(
            key: "weekly", label: "wk", usedPercent: 72, resetAt: now.timeIntervalSince1970 + 77 * 3_600)
        #expect(weekly.budgetDescription(now: now) == "28% left · 8.7%/day available")
        let session = UsageWindow(
            key: "5h", label: "5h", usedPercent: 30, resetAt: now.timeIntervalSince1970 + 2 * 3_600)
        let projected = session.estimated(percent: 80)
        #expect(projected.budgetDescription(now: now) == "~20% left · 10.0%/hour available")
        #expect(projected.forecastDescription(now: now) == "May run out 1h 15m early")
        #expect(session.forecastDescription(now: now) == nil)
    }

    @Test func spendBudgetUsesExactAmountsEvenWhenRoundedToFull() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        func window(_ used: Double) -> UsageWindow {
            UsageWindow(
                key: "monthly", label: "Monthly", usedPercent: 100, resetAt: now.timeIntervalSince1970 + 2 * 86_400,
                usedAmount: used, limitAmount: 800, currency: "USD")
        }
        #expect(!window(797).isAtLimit)
        #expect(window(797).budgetDescription(now: now) == "$3.00 left · $1.50/day available")
        #expect(window(799.99).budgetDescription(now: now.addingTimeInterval(-86_400)) == "$0.01 left · <$0.01/day available")
        #expect(window(800).isAtLimit)
        #expect(window(800).budgetDescription(now: now) == nil)
        #expect(window(800).forecastDescription(now: now) == nil)
    }

    @Test func forecastRequiresEnoughTimeAndUsageOverPace() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        func forecast(_ used: Int, elapsedHours: Double) -> String? {
            UsageWindow(
                key: "weekly", label: "wk", usedPercent: used,
                resetAt: now.timeIntervalSince1970 + (168 - elapsedHours) * 3_600).forecastDescription(now: now)
        }
        #expect(forecast(50, elapsedHours: 69) == "May run out 1d 6h early")
        #expect(forecast(50, elapsedHours: 1) == nil)
        #expect(forecast(20, elapsedHours: 18) == nil)
        #expect(forecast(50, elapsedHours: 82) == nil)
    }

    @Test func missingOrExpiredResetDoesNotSuggestARate() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let unknown = UsageWindow(key: "weekly", label: "wk", usedPercent: 60)
        #expect(unknown.budgetDescription(now: now) == "40% left")
        #expect(unknown.forecastDescription(now: now) == nil)
        let expired = UsageWindow(key: "weekly", label: "wk", usedPercent: 60, resetAt: now.timeIntervalSince1970)
        #expect(expired.budgetDescription(now: now) == nil)
        #expect(expired.forecastDescription(now: now) == nil)
    }

    /// A scratch ledger with pcode's `usage_events` schema.
    final class ScratchLedger {
        let directory: URL
        let path: String

        init() {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("pcode-ledger-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            path = directory.appendingPathComponent("usage_ledger.sqlite3").path
            exec("""
                CREATE TABLE usage_events (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, profile_id TEXT NOT NULL,
                    provider TEXT NOT NULL, model TEXT NOT NULL, input_tokens INTEGER NOT NULL DEFAULT 0,
                    output_tokens INTEGER NOT NULL DEFAULT 0, cache_read_tokens INTEGER NOT NULL DEFAULT 0,
                    cache_write_tokens INTEGER NOT NULL DEFAULT 0, cache_write_1h_tokens INTEGER NOT NULL DEFAULT 0,
                    api_cost_usd REAL, source_hash TEXT UNIQUE);
                CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                """)
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
        }

        var ledger: UsageLedger { UsageLedger(path: path) }

        func add(
            ts: Double,
            cost: Double?,
            provider: String = "claude",
            model: String = "claude-sonnet-4-6",
            profile: UUID = Profile.defaultID
        ) {
            let costSQL = cost.map { String($0) } ?? "NULL"
            exec("""
                INSERT INTO usage_events (ts, profile_id, provider, model, api_cost_usd)
                VALUES (\(ts), '\(profile.uuidString)', '\(provider)', '\(model)', \(costSQL));
                """)
        }

        private func exec(_ sql: String) {
            var db: OpaquePointer?
            guard sqlite3_open(path, &db) == SQLITE_OK else { return }
            defer { sqlite3_close(db) }
            sqlite3_exec(db, sql, nil, nil, nil)
        }
    }

    @Test func ledgerSumsCostByProfileProviderAndRange() throws {
        let scratch = ScratchLedger()
        let other = UUID()
        scratch.add(ts: 100, cost: 1.0)
        scratch.add(ts: 200, cost: 2.5)
        scratch.add(ts: 250, cost: nil)
        scratch.add(ts: 300, cost: 4.0)
        scratch.add(ts: 200, cost: 8.0, provider: "openai-codex")
        scratch.add(ts: 200, cost: 16.0, profile: other)
        let connection = try #require(scratch.ledger.open())
        #expect(connection.cost(profileID: Profile.defaultID, provider: "claude", from: 150, to: 300) == 6.5)
        #expect(connection.cost(profileID: Profile.defaultID, provider: "claude", from: 400, to: 500) == 0)
        #expect(connection.cost(profileID: other, provider: "claude", from: 0, to: 500) == 16.0)
        #expect(UsageLedger(path: scratch.path + ".missing").open() == nil)
    }

    @Test func ledgerSplitsAntigravityGroups() throws {
        let scratch = ScratchLedger()
        scratch.add(ts: 100, cost: 1.0, provider: "antigravity", model: "antigravity:gemini-3-pro")
        scratch.add(ts: 100, cost: 2.0, provider: "antigravity", model: "claude-opus-4-6[1m]")
        scratch.add(ts: 100, cost: 4.0, provider: "antigravity", model: "gpt-5.2+high")
        let connection = try #require(scratch.ledger.open())
        let id = Profile.defaultID
        #expect(connection.cost(profileID: id, provider: "antigravity", from: 0, to: 200, group: "Gemini") == 1.0)
        #expect(connection.cost(profileID: id, provider: "antigravity", from: 0, to: 200, group: "Claude / GPT") == 6.0)
        #expect(connection.cost(profileID: id, provider: "antigravity", from: 0, to: 200) == 7.0)
        #expect(UsageLedger.normalizedModelName("claude:claude-opus-4-6[1m]+high") == "claude-opus-4-6")
    }

    @Test func ledgerDefaultPathFollowsPythonResolution() {
        #expect(UsageLedger.defaultPath(environment: ["PCODE_USAGE_LEDGER": "/x/l.sqlite3"]) == "/x/l.sqlite3")
        #expect(UsageLedger.defaultPath(environment: ["XDG_STATE_HOME": "/s"]) == "/s/pcode/usage_ledger.sqlite3")
    }

    @Test func baselineLearnsTheSmallerRate() {
        // First sync: 20% for $10 of pcode spend gives 2 points per dollar.
        let first = UsageBaseline.synced(percent: 20, resetAt: 10_000, cost: 10, previous: nil)
        #expect(first.rate == 2)
        #expect(first.estimate(cost: 10) == nil)
        #expect(first.estimate(cost: 13) == 26)
        #expect(first.estimate(cost: 1_000) == 100)

        // Next sync: +2 points for +$4 is 0.5/$, lower than the window's 22/14, so it wins.
        let second = UsageBaseline.synced(percent: 22, resetAt: 10_000, cost: 14, previous: first)
        #expect(second.rate == 0.5)

        // A flat percentage over real spend still lowers the rate.
        let flat = UsageBaseline.synced(percent: 22, resetAt: 10_000, cost: 15, previous: second)
        #expect(flat.rate == 0.5)

        // A new window with nothing to learn from keeps the last rate.
        let fresh = UsageBaseline.synced(percent: 0, resetAt: 30_000, cost: 0, previous: second)
        #expect(fresh.rate == 0.5)
        #expect(fresh.estimate(cost: 4) == 2)

        // Idle or external-usage TTL sync in the same window must not revert to inflated windowRate.
        let idle = UsageBaseline.synced(percent: 22, resetAt: 10_000, cost: 14, previous: second)
        #expect(idle.rate == 0.5)
        let externalSpend = UsageBaseline.synced(percent: 50, resetAt: 10_000, cost: 14, previous: second)
        #expect(externalSpend.rate == 0.5)

        // Negative deltaPercent in the same window must not invent a bogus rate from a dip.
        let dipped = UsageBaseline.synced(percent: 20, resetAt: 10_000, cost: 15, previous: second)
        #expect(dipped.rate == 0.5)

        // Saturated 100% (e.g. extra usage continuing past limit) keeps the learned rate.
        let saturated = UsageBaseline.synced(percent: 100, resetAt: 10_000, cost: 200, previous: second)
        #expect(saturated.rate == 0.5)
        #expect(saturated.estimate(cost: 250) == nil)

        // Non-finite and huge costs never overflow Int.
        #expect(first.estimate(cost: .infinity) == nil)
        #expect(first.estimate(cost: .nan) == nil)
        #expect(first.estimate(cost: 1e300) == 100)

        // No rate yet: no estimate.
        let unknown = UsageBaseline.synced(percent: 1, resetAt: 10_000, cost: 0.01, previous: nil)
        #expect(unknown.rate == nil)
        #expect(unknown.estimate(cost: 5) == nil)
    }

    @Test @MainActor func storeProjectsBetweenSyncsAndSyncsNearTheLimit() throws {
        let scratch = ScratchLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let reset = t0.timeIntervalSince1970 + 3 * 3600
        let windowStart = reset - 5 * 3600
        scratch.add(ts: windowStart + 60, cost: 10)

        var fetches = 0
        var percent = 20
        let store = UsageStore(
            ttl: 300,
            syncCooldown: 60,
            cacheDefaults: nil,
            ledger: scratch.ledger
        ) { provider, _, done in
            fetches += 1
            done(.success(ProviderUsage(
                provider: provider,
                windows: [UsageWindow(key: "5h", label: "5h", usedPercent: percent, resetAt: reset)])))
        }
        let model = "claude:claude-sonnet"

        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0)
        #expect(fetches == 1)
        #expect(store.windows(forModel: model).map(\.usedPercent) == [20])
        #expect(store.windows(forModel: model).first?.isEstimated == false)

        // $2 more pcode spend at 2 points per dollar: the pill moves to ~24% with no fetch.
        scratch.add(ts: t0.timeIntervalSince1970 + 30, cost: 2)
        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0.addingTimeInterval(40))
        #expect(fetches == 1)
        let window = try #require(store.windows(forModel: model).first)
        #expect(window.usedPercent == 24)
        #expect(window.syncedPercent == 20)
        #expect(window.titleBarValue(verbose: true) == "~24%")
        #expect(window.meterTooltip(now: t0.addingTimeInterval(40)).contains("last sync (20%)"))
        #expect(store.usageByProvider["claude"]?.windows.first?.usedPercent == 20)
        #expect(store.usageByProvider["claude"]?.windows.first?.titleBarValue(verbose: true) == "20%")

        // Drifting 10+ points from the sync asks for a real one, but only after syncCooldown.
        scratch.add(ts: t0.timeIntervalSince1970 + 45, cost: 3)
        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0.addingTimeInterval(50))
        #expect(store.windows(forModel: model).first?.usedPercent == 30)
        #expect(fetches == 1)
        percent = 27
        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0.addingTimeInterval(70))
        #expect(fetches == 2)
        // The real value replaces the estimate until more spend arrives.
        #expect(store.windows(forModel: model).map(\.usedPercent) == [27])
        #expect(store.windows(forModel: model).first?.isEstimated == false)
    }

    @Test @MainActor func aPlanThatStopsReportingLimitsShowsWhereToLookInstead() throws {
        let scratch = ScratchLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        scratch.add(ts: t0.timeIntervalSince1970 - 60, cost: 10, provider: "openai-codex")
        let answer = #"{"provider":"openai-codex","windows":[],"manage_url":"https://chatgpt.com/#settings/Usage","manage_hint":"Or run codex login for live meters"}"#
        let limits = ProviderUsage(
            provider: "openai-codex",
            windows: [UsageWindow(
                key: "5h", label: "5h", usedPercent: 40, resetAt: t0.timeIntervalSince1970 + 3600)])
        var results = [limits, try JSONDecoder().decode(ProviderUsage.self, from: Data(answer.utf8))]
        let store = UsageStore(ttl: 300, cacheDefaults: nil, ledger: scratch.ledger) { _, _, done in
            done(.success(results.removeFirst()))
        }
        let model = "openai-codex:gpt-6.2-sol"
        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0)
        #expect(store.windows(forModel: model).count == 1)

        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0.addingTimeInterval(301))
        #expect(store.windows(forModel: model).isEmpty)
        let shown = try #require(store.displayUsage(forProvider: "openai-codex"))
        #expect(shown.manageURL?.host() == "chatgpt.com")
        #expect(shown.manageHint == "Or run codex login for live meters")
        #expect(store.errorByProvider["openai-codex"] == nil)

        // Legacy cached payloads without manage_hint still decode, and manageHint round-trips.
        let legacyJSON = #"{"provider":"openai-codex","windows":[],"manage_url":"https://chatgpt.com/#settings/Usage"}"#
        let legacy = try JSONDecoder().decode(ProviderUsage.self, from: Data(legacyJSON.utf8))
        #expect(legacy.manageURL?.host() == "chatgpt.com" && legacy.manageHint == nil)
        let roundTripped = try JSONDecoder().decode(ProviderUsage.self, from: try JSONEncoder().encode(shown))
        #expect(roundTripped.manageHint == "Or run codex login for live meters")
        // Non-HTTPS manage_url values are rejected safely without breaking decode.
        let unsafeJSON = #"{"provider":"openai-codex","windows":[],"manage_url":"http://chatgpt.com/#settings/Usage"}"#
        #expect(try JSONDecoder().decode(ProviderUsage.self, from: Data(unsafeJSON.utf8)).manageURL == nil)

        // A transient failure preserves prior live windows and baselines, and on a first-read
        // failure still surfaces manageURL alongside the error.
        let manage = try #require(URL(string: "https://chatgpt.com/#settings/Usage"))
        var failResults: [UsageStore.FetchResult] = [
            .failure("Could not read Codex CLI usage.", email: "dev@example.com", manageURL: manage),
            .success(limits),
            .failure("Could not read Codex CLI usage.", email: "dev@example.com", manageURL: manage),
        ]
        let failStore = UsageStore(ttl: 300, failureBackoff: 120, cacheDefaults: nil, ledger: scratch.ledger) { _, _, done in
            done(failResults.removeFirst())
        }
        failStore.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0)
        #expect(failStore.displayUsage(forProvider: "openai-codex") == nil)
        #expect(failStore.manageURLByProvider["openai-codex"] == manage)
        #expect(failStore.errorByProvider["openai-codex"] == "Could not read Codex CLI usage.")

        failStore.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0.addingTimeInterval(121))
        #expect(failStore.windows(forModel: model).map(\.usedPercent) == [40])
        #expect(failStore.manageURLByProvider["openai-codex"] == nil)
        #expect(failStore.errorByProvider["openai-codex"] == nil)

        failStore.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0.addingTimeInterval(422))
        #expect(failStore.windows(forModel: model).map(\.usedPercent) == [40])
        #expect(failStore.errorByProvider["openai-codex"] == "Could not read Codex CLI usage.")

        // Quota spill works for a hot ChatGPT lead when live meters are available.
        let hotStore = UsageStore(ttl: 300, cacheDefaults: nil) { provider, _, done in
            if provider == "openai-codex" {
                done(.success(ProviderUsage(provider: provider, windows: [
                    UsageWindow(key: "weekly", label: "wk", usedPercent: 95, resetAt: t0.timeIntervalSince1970 + 3 * 86_400),
                ])))
            } else {
                done(.success(ProviderUsage(provider: provider, windows: [
                    UsageWindow(key: "weekly", label: "wk", usedPercent: 10, resetAt: t0.timeIntervalSince1970 + 3 * 86_400),
                ])))
            }
        }
        hotStore.refreshAll(directory: "/tmp", now: t0)
        let decision = ImplementationRouting.decide(
            usage: hotStore, models: ["claude:claude-opus-latest"], reserve: 20, now: t0)
        #expect(decision?.routes["openai-codex"] == "claude:claude-opus-latest")
    }

    @Test @MainActor func baselinesSurviveReloadAndClearOnAccountSwitch() throws {
        let scratch = ScratchLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let reset = t0.timeIntervalSince1970 + 3 * 3600
        let windowStart = reset - 5 * 3600
        scratch.add(ts: windowStart + 60, cost: 10)

        let suite = "PCodeUsageEstimateTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var email = "a@example.com"
        var percent = 20
        let makeStore = {
            UsageStore(
                ttl: 300,
                syncCooldown: 60,
                cacheDefaults: defaults,
                cacheKey: "cache",
                ledger: scratch.ledger
            ) { provider, _, done in
                done(.success(ProviderUsage(
                    provider: provider,
                    windows: [UsageWindow(key: "5h", label: "5h", usedPercent: percent, resetAt: reset)],
                    email: email)))
            }
        }
        let model = "claude:claude-sonnet"
        let first = makeStore()
        first.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0)

        // Reloaded store immediately projects from persisted baseline without refetching.
        scratch.add(ts: t0.timeIntervalSince1970 + 30, cost: 2)
        let reloaded = makeStore()
        reloaded.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0.addingTimeInterval(40))
        #expect(reloaded.windows(forModel: model).first?.usedPercent == 24)
        #expect(reloaded.windows(forModel: model).first?.isEstimated == true)

        // Switching accounts clears the old baseline so the old rate doesn't carry over.
        email = "b@example.com"
        percent = 1
        reloaded.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(100))
        scratch.add(ts: t0.timeIntervalSince1970 + 110, cost: 2)
        reloaded.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0.addingTimeInterval(120))
        // percent=1 is below minimumPercent (3) and old baseline was cleared, so no estimate.
        #expect(reloaded.windows(forModel: model).first?.usedPercent == 1)
        #expect(reloaded.windows(forModel: model).first?.isEstimated == false)
    }

    @Test @MainActor func storeSyncsWhenEstimateCrossesPaceOrWindowResets() {
        let scratch = ScratchLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        // 1 hour into a 5h window -> even pace is 20%. At 24% we are onTrack (< minimumUsed 25).
        let reset = t0.timeIntervalSince1970 + 4 * 3600
        let windowStart = reset - 5 * 3600
        scratch.add(ts: windowStart + 60, cost: 12)

        var fetches = 0
        var percent = 24
        var currentReset = reset
        let store = UsageStore(
            ttl: 300,
            syncCooldown: 60,
            cacheDefaults: nil,
            ledger: scratch.ledger
        ) { provider, _, done in
            fetches += 1
            done(.success(ProviderUsage(
                provider: provider,
                windows: [UsageWindow(key: "5h", label: "5h", usedPercent: percent, resetAt: currentReset)])))
        }
        let model = "claude:claude-sonnet"

        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0)
        #expect(fetches == 1)

        // +$2 at 2 pts/$ pushes estimate from 24% to 28% (crossing minimumUsed & >5 pts over 20% pace).
        // Even though drift is only 4 pts (< 10) and well below 80%, crossing into `.over` triggers a sync.
        scratch.add(ts: t0.timeIntervalSince1970 + 65, cost: 2)
        percent = 28
        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0.addingTimeInterval(70))
        #expect(fetches == 2)

        // When the window's reset time passes before TTL expires, it triggers a sync once past cooldown.
        let pastReset = Date(timeIntervalSince1970: reset + 10)
        // Re-sync 100s before reset (well past ttl from t0) so ttl is not expired at pastReset.
        let beforeReset = Date(timeIntervalSince1970: reset - 100)
        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: beforeReset)
        #expect(fetches == 3)
        percent = 0
        currentReset = reset + 5 * 3600
        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: pastReset)
        #expect(fetches == 4)
        #expect(store.windows(forModel: model).first?.usedPercent == 0)
    }

    @Test @MainActor func storeSyncsAt80PercentThresholdAndSkipsHiddenProviders() {
        let scratch = ScratchLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        // Near the end of the 5h window (even pace 90%), so 78% -> 80% stays onTrack and drift is only 2 pts.
        let reset = t0.timeIntervalSince1970 + 1800
        let windowStart = reset - 5 * 3600
        scratch.add(ts: windowStart + 60, cost: 39) // 78% / $39 = 2 pts/$

        var fetchedProviders: [String] = []
        var claudePercent = 78
        let store = UsageStore(
            ttl: 300,
            syncCooldown: 60,
            cacheDefaults: nil,
            ledger: scratch.ledger
        ) { provider, _, done in
            fetchedProviders.append(provider)
            let pct = provider == "claude" ? claudePercent : 20
            done(.success(ProviderUsage(
                provider: provider,
                windows: [UsageWindow(key: "5h", label: "5h", usedPercent: pct, resetAt: reset)])))
        }

        // Seed both claude and openai-codex, then hide openai-codex.
        store.refreshAll(directory: "/tmp", force: true, now: t0)
        #expect(fetchedProviders.count == UsageStore.orderedProviders.count)
        store.toggleHidden("openai-codex")
        fetchedProviders.removeAll()

        // +$1 pushes claude from 78% -> 80% (only +2 pts drift, still onTrack), hitting estimateSyncPercent.
        scratch.add(ts: t0.timeIntervalSince1970 + 65, cost: 1)
        claudePercent = 80
        store.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0.addingTimeInterval(70))
        #expect(fetchedProviders == ["claude"])

        // Once reset passes, refreshRecentIfNeeded must NOT sync hidden openai-codex.
        fetchedProviders.removeAll()
        let beforeReset = Date(timeIntervalSince1970: reset - 100)
        store.refreshRecentIfNeeded(activeModel: "claude:claude-sonnet", directory: "/tmp", now: beforeReset)
        #expect(!fetchedProviders.contains("openai-codex"))
        fetchedProviders.removeAll()
        let pastReset = Date(timeIntervalSince1970: reset + 10)
        store.refreshRecentIfNeeded(activeModel: "claude:claude-sonnet", directory: "/tmp", now: pastReset)
        #expect(fetchedProviders.contains("claude"))
        #expect(!fetchedProviders.contains("openai-codex"))
    }

    @Test @MainActor func storeProjectsAntigravityGroupsIndependently() throws {
        let scratch = ScratchLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let reset = t0.timeIntervalSince1970 + 3 * 3600
        let windowStart = reset - 5 * 3600
        scratch.add(ts: windowStart + 60, cost: 10, provider: "antigravity", model: "antigravity:gemini-3-pro")
        scratch.add(ts: windowStart + 60, cost: 10, provider: "antigravity", model: "antigravity:claude-opus-4-6")

        let store = UsageStore(
            ttl: 300,
            syncCooldown: 60,
            cacheDefaults: nil,
            ledger: scratch.ledger
        ) { provider, _, done in
            let gemini = UsageWindow(key: "5h", label: "5h", usedPercent: 20, resetAt: reset)
            let claude = UsageWindow(key: "5h", label: "5h", usedPercent: 10, resetAt: reset)
            done(.success(ProviderUsage(
                provider: provider,
                windows: [gemini],
                groups: [
                    UsageGroup(name: "Gemini", windows: [gemini]),
                    UsageGroup(name: "Claude / GPT", windows: [claude]),
                ])))
        }

        store.refreshIfNeeded(forModel: "antigravity:gemini-3-pro", directory: "/tmp", now: t0)

        // Add spend only to Claude/GPT; Gemini must stay synced at 20% while Claude/GPT moves to ~12%.
        scratch.add(ts: t0.timeIntervalSince1970 + 20, cost: 2, provider: "antigravity", model: "antigravity:claude-opus-4-6")
        store.refreshIfNeeded(
            forModel: "antigravity:claude-opus-4-6",
            directory: "/tmp",
            now: t0.addingTimeInterval(30))

        let geminiWin = try #require(store.windows(forModel: "antigravity:gemini-3-pro").first)
        let claudeWin = try #require(store.windows(forModel: "antigravity:claude-opus-4-6").first)
        #expect(geminiWin.usedPercent == 20)
        #expect(geminiWin.isEstimated == false)
        #expect(claudeWin.usedPercent == 12)
        #expect(claudeWin.isEstimated == true)
    }

    @Test @MainActor func storeIsolatesProfilesAndClearsEstimatesOnLogout() throws {
        let scratch = ScratchLedger()
        let workProfile = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let reset = t0.timeIntervalSince1970 + 3 * 3600
        let windowStart = reset - 5 * 3600
        scratch.add(ts: windowStart + 60, cost: 10, profile: Profile.defaultID)
        scratch.add(ts: windowStart + 60, cost: 5, profile: workProfile)

        let suite = "PCodeUsageEstimateProfileTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var loggedOut = false
        let store = UsageStore(
            ttl: 300,
            syncCooldown: 60,
            cacheDefaults: defaults,
            cacheKey: "cache",
            profileResolver: { $0.hasPrefix("/work") ? workProfile : Profile.defaultID },
            ledger: scratch.ledger
        ) { provider, _, done in
            if loggedOut {
                done(.success(ProviderUsage(provider: provider, windows: [])))
            } else {
                done(.success(ProviderUsage(
                    provider: provider,
                    windows: [UsageWindow(key: "5h", label: "5h", usedPercent: 20, resetAt: reset)])))
            }
        }
        let model = "claude:claude-sonnet"

        // Sync both profiles.
        store.refreshIfNeeded(forModel: model, directory: "/default", now: t0)
        store.refreshIfNeeded(forModel: model, directory: "/work", now: t0)

        // Add $1 to default (rate 2 -> 22%) and $1 to work (rate 4 -> 24%).
        scratch.add(ts: t0.timeIntervalSince1970 + 20, cost: 1, profile: Profile.defaultID)
        scratch.add(ts: t0.timeIntervalSince1970 + 20, cost: 1, profile: workProfile)

        store.refreshIfNeeded(forModel: model, directory: "/work", now: t0.addingTimeInterval(30))
        #expect(store.windows(forModel: model).first?.usedPercent == 24)
        // Switching to default on a non-subscription model still recomputes default's estimates.
        store.refreshIfNeeded(forModel: "anthropic:claude-sonnet", directory: "/default", now: t0.addingTimeInterval(31))
        #expect(store.windows(forModel: model).first?.usedPercent == 22)

        // Monitoring an inactive profile projects its own spend, not the title bar's.
        scratch.add(ts: t0.timeIntervalSince1970 + 32, cost: 2, profile: workProfile)
        store.refreshDrawer(profileID: workProfile, directory: "/default", now: t0.addingTimeInterval(35))
        #expect(store.displayBucket(for: workProfile).usageByProvider["claude"]?.windows.first?.usedPercent == 32)
        #expect(store.windows(forModel: model).first?.usedPercent == 22)
        // Crossing the drift threshold syncs the pinned profile after cooldown.
        store.refreshDrawer(profileID: workProfile, directory: "/default", now: t0.addingTimeInterval(65))
        #expect(store.displayBucket(for: workProfile).usageByProvider["claude"]?.windows.first?.usedPercent == 20)
        #expect(store.activeProfileID == Profile.defaultID)

        // Logout / empty limits clears baselines and estimates.
        loggedOut = true
        store.refreshAll(directory: "/default", force: true, now: t0.addingTimeInterval(40))
        #expect(store.windows(forModel: model).isEmpty)
        #expect(store.estimatedUsageByProvider["claude"] == nil)
    }

    @Test func ledgerReadsUncheckpointedWALWrites() throws {
        let scratch = ScratchLedger()
        var writer: OpaquePointer?
        #expect(sqlite3_open(scratch.path, &writer) == SQLITE_OK)
        defer { sqlite3_close(writer) }
        #expect(sqlite3_exec(writer, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK)
        let insertSQL = """
            INSERT INTO usage_events (ts, profile_id, provider, model, api_cost_usd)
            VALUES (1000, '\(Profile.defaultID.uuidString)', 'claude', 'claude-sonnet-4-6', 3.5);
            """
        #expect(sqlite3_exec(writer, insertSQL, nil, nil, nil) == SQLITE_OK)

        // Read from a separate read-only connection while writer still holds the WAL open.
        let reader = try #require(scratch.ledger.open())
        #expect(reader.cost(profileID: Profile.defaultID, provider: "claude", from: 0, to: 2000) == 3.5)
    }

    @Test @MainActor func recordsZeroCostBaselineBeforeLedgerFileExists() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-fresh-ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("usage_ledger.sqlite3").path

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let reset = t0.timeIntervalSince1970 + 3 * 3600
        var percent = 20
        let store = UsageStore(
            ttl: 300,
            syncCooldown: 60,
            cacheDefaults: nil,
            ledger: UsageLedger(path: dbPath)
        ) { provider, _, done in
            done(.success(ProviderUsage(
                provider: provider,
                windows: [UsageWindow(key: "5h", label: "5h", usedPercent: percent, resetAt: reset)])))
        }
        let model = "claude:claude-sonnet"

        // First sync runs before the ledger file exists (external spend already at 20%).
        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0)
        #expect(store.windows(forModel: model).first?.usedPercent == 20)

        // First pcode turn creates the ledger DB and records $2 of spend, then the next sync reads 24%.
        var db: OpaquePointer?
        #expect(sqlite3_open(dbPath, &db) == SQLITE_OK)
        let sql = """
            CREATE TABLE usage_events (
                id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, profile_id TEXT NOT NULL,
                provider TEXT NOT NULL, model TEXT NOT NULL, api_cost_usd REAL);
            INSERT INTO usage_events (ts, profile_id, provider, model, api_cost_usd)
            VALUES (\(t0.timeIntervalSince1970 + 60), '\(Profile.defaultID.uuidString)', 'claude', 'claude-sonnet', 2.0);
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        percent = 24
        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0.addingTimeInterval(310))

        // Delta rate is (24 - 20) / (2 - 0) = 2 pts/$ (not windowRate 24 / 2 = 12 pts/$).
        // Another $2 of local spend should project 24 + 4 = 28%, not 48%.
        #expect(sqlite3_open(dbPath, &db) == SQLITE_OK)
        let sql2 = """
            INSERT INTO usage_events (ts, profile_id, provider, model, api_cost_usd)
            VALUES (\(t0.timeIntervalSince1970 + 320), '\(Profile.defaultID.uuidString)', 'claude', 'claude-sonnet', 2.0);
            """
        #expect(sqlite3_exec(db, sql2, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0.addingTimeInterval(330))
        #expect(store.windows(forModel: model).first?.usedPercent == 28)
        #expect(store.windows(forModel: model).first?.isEstimated == true)
    }
}

struct ImplementationRoutingTests {
    @Test @MainActor func autoUsesFreshQuotaAndRecoversOnReset() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let store = UsageStore(cacheDefaults: nil, profileResolver: { _ in Profile.defaultID }) { provider, _, done in
            let window: UsageWindow
            switch provider {
            case "claude":
                window = UsageWindow(key: "5h", label: "5h", usedPercent: 90, resetAt: now.timeIntervalSince1970 + 120)
            case "openai-codex":
                window = UsageWindow(key: "weekly", label: "wk", usedPercent: 50, resetAt: now.timeIntervalSince1970 + 6 * 86400)
            default:
                window = UsageWindow(key: "5h", label: "5h", usedPercent: 8)
            }
            done(.success(ProviderUsage(provider: provider, windows: [window], groups: nil)))
        }
        store.refreshAll(directory: "/tmp", now: now)
        let pool = ["claude:a", "google:b", "openai-codex:c", "antigravity:d", "antigravity:e"]
        func decision(_ elapsed: Double, models: [String]) -> ImplementationRouting.Decision? {
            ImplementationRouting.decide(usage: store, models: models, reserve: 15, now: now.addingTimeInterval(elapsed))
        }
        #expect(decision(30, models: pool)?.routes == ["claude": "antigravity:d", "openai-codex": "antigravity:d"])
        #expect(decision(30, models: pool)?.updatedAt == now.timeIntervalSince1970)
        #expect(decision(120, models: pool)?.routes == ["openai-codex": "antigravity:d"])
        #expect(decision(900, models: pool) == nil)
        // Claude (90% used) is past its own 15% reserve, so it can't take Codex's work either.
        #expect(decision(0, models: ["claude:a", "openai-codex:c"]) == nil)
        #expect(decision(0, models: ["google:b", "openai:x"])?.routes["claude"] == "google:b")
    }

    @Test @MainActor func autoSeparatesAntigravityLeadQuotas() {
        let now = Date()
        let store = UsageStore(cacheDefaults: nil, profileResolver: { _ in Profile.defaultID }) { provider, _, done in
            let full = UsageWindow(key: "5h", label: "5h", usedPercent: 99)
            // No Claude/GPT data: the title bar's fallback must not trigger a route.
            done(.success(ProviderUsage(provider: provider, windows: [full], groups: [
                UsageGroup(name: "Gemini", windows: [full]),
            ])))
        }
        store.refreshIfNeeded(forModel: "antigravity:claude-sonnet-5", directory: "/tmp", now: now)
        let decision = ImplementationRouting.decide(
            usage: store, models: ["claude:a"], reserve: 20, now: now)
        #expect(decision?.routes == ["antigravity:gemini": "claude:a"])
    }

    @Test @MainActor func autoRanksWorkersByTheirTightestWindow() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let store = UsageStore(cacheDefaults: nil, profileResolver: { _ in Profile.defaultID }) { provider, _, done in
            // Halfway through each window. Codex has 45 points to spare on the
            // short window but only 5 on weekly, versus 20 on both for Antigravity.
            let windows = [
                UsageWindow(key: "5h", label: "5h", usedPercent: provider == "openai-codex" ? 5 : 30,
                                 resetAt: now.timeIntervalSince1970 + 9_000),
                UsageWindow(key: "weekly", label: "wk", usedPercent: provider == "claude" ? 99 : (provider == "openai-codex" ? 45 : 30),
                                 resetAt: now.timeIntervalSince1970 + 302_400),
            ]
            done(.success(ProviderUsage(provider: provider, windows: windows, groups: nil)))
        }
        store.refreshAll(directory: "/tmp", now: now)
        let decision = ImplementationRouting.decide(
            usage: store, models: ["openai-codex:a", "antigravity:b", "antigravity:c"], reserve: 20, now: now)
        #expect(decision?.routes == ["claude": "antigravity:b"])
    }

    @Test @MainActor func preferencesRoundTripAndProfilesStaySeparate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let routing = ImplementationRouting(directory: dir)
        #expect(routing.mode == "off")
        #expect(routing.models == ["antigravity:gemini-4-neon", "claude:claude-opus-latest"])
        routing.models = ["antigravity:gemini-4-hydrogen", "claude:claude-sonnet-5"]
        #expect(routing.models == ["antigravity:gemini-4-hydrogen", "claude:claude-sonnet-5"])
        routing.models = []
        routing.mode = "auto"
        #expect(routing.mode == "off")
        routing.models = ["google:b", "claude:a"]
        routing.reserve = 25
        // Manual routing is gone: setting it reads back as off and never routes.
        routing.mode = "manual"
        #expect(routing.mode == "off")
        #expect(routing.workerRoute(for: "claude:a", profileID: Profile.defaultID) == nil)
        routing.spillEnabled = true
        #expect(routing.mode == "auto")
        let copy = ImplementationRouting(directory: dir)
        #expect(copy.models == routing.models)
        #expect(copy.mode == "auto")
        #expect(copy.spillEnabled)
        #expect(copy.reserve == 25)
        let other = UUID()
        let store = UsageStore(
            routing: { routing }, cacheDefaults: nil,
            profileResolver: { $0 == "/other" ? other : Profile.defaultID }
        ) { provider, _, done in
            let window = UsageWindow(key: "5h", label: "5h", usedPercent: 100)
            done(.success(ProviderUsage(provider: provider, windows: [window], groups: nil)))
        }
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        store.refreshIfNeeded(forModel: "claude:a", directory: "/default", now: now)
        store.refreshIfNeeded(forModel: "openai-codex:c", directory: "/other", now: now)
        let file = dir.appendingPathComponent("implementation-routing.json")
        let data = try Data(contentsOf: file)
        // A file cannot be used as a config directory; failed saves must not appear applied.
        let broken = ImplementationRouting(directory: file)
        broken.models = ["google:b"]
        #expect(broken.saveError != nil)
        #expect(!broken.canEnable)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(root["version"] as? Int == ImplementationRouting.schemaVersion)
        let profiles = try #require(root["profiles"] as? [String: [String: Any]])
        #expect(profiles[Profile.defaultID.uuidString.lowercased()]?["routes"] as? [String: String] == ["claude": "google:b"])
        #expect(profiles[other.uuidString.lowercased()]?["routes"] as? [String: String] == ["openai-codex": "google:b"])
        #expect(profiles[other.uuidString.lowercased()]?["updated_at"] as? Double == now.timeIntervalSince1970)
    }

    @Test @MainActor func versionOneMovesItsPinnedOpusToLatestOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("implementation-routing.json")
        let old = #"{"mode":"off","models":["claude:claude-opus-5-5","google:b"],"profiles":{},"reserve":0,"version":1}"#
        try Data(old.utf8).write(to: file)
        let routing = ImplementationRouting(directory: dir)
        #expect(routing.models == ["claude:claude-opus-latest", "google:b"])
        // A pin chosen after the move stays pinned.
        routing.models = ["claude:claude-opus-5-5"]
        #expect(ImplementationRouting(directory: dir).models == ["claude:claude-opus-5-5"])
    }

    @Test @MainActor func olderConfigWithoutVersionDecodesAndWritesCurrentVersion() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("implementation-routing.json")
        let legacyJSON = #"{"expires_at":1,"mode":"manual","models":["google:b","claude:a"],"profiles":{},"reserve":15}"#
        try Data(legacyJSON.utf8).write(to: file)

        let routing = ImplementationRouting(directory: dir)
        #expect(routing.saveError == nil)
        // A stored `manual` reads as off and is rewritten as off; `expires_at` is dropped.
        #expect(routing.mode == "off")
        #expect(routing.models == ["google:b", "claude:a"])
        #expect(routing.reserve == 15)

        routing.reserve = 20
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(root["version"] as? Int == ImplementationRouting.schemaVersion)
        #expect(root["mode"] as? String == "off")
        #expect(root["expires_at"] == nil)
    }

    @Test @MainActor func autoGradedPressureRoutesAmongOverPaceAlternativesAndSkipsAtLimit() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let halfFiveHour = now.timeIntervalSince1970 + 9_000 // evenPace = 50%
        var usedByProvider: [String: Int] = ["claude": 100, "openai-codex": 60, "antigravity": 56]
        var resetByProvider: [String: Double] = [
            "claude": halfFiveHour,
            "openai-codex": halfFiveHour,
            "antigravity": halfFiveHour,
        ]
        let store = UsageStore(cacheDefaults: nil, profileResolver: { _ in Profile.defaultID }) { provider, _, done in
            let window = UsageWindow(
                key: "5h", label: "5h",
                usedPercent: usedByProvider[provider] ?? 0,
                resetAt: resetByProvider[provider])
            done(.success(ProviderUsage(provider: provider, windows: [window], groups: nil)))
        }

        // Lead at 100%, both alternatives mildly over pace (60% -> -10, 56% -> -6): pick best (-6).
        store.refreshAll(directory: "/tmp", force: true, now: now)
        let first = ImplementationRouting.decide(
            usage: store, models: ["openai-codex:c", "antigravity:d"], reserve: 20, now: now)
        #expect(first?.routes == ["claude": "antigravity:d", "openai-codex": "antigravity:d"])

        // Candidate at limit/100% is never chosen even if its evenPace gives a higher score than lead.
        usedByProvider = ["claude": 100, "openai-codex": 100, "antigravity": 100]
        resetByProvider = [
            "claude": now.timeIntervalSince1970 + 14_400, // evenPace = 20% -> score -80
            "openai-codex": now.timeIntervalSince1970 + 1_800, // evenPace = 90% -> score -10
            "antigravity": now.timeIntervalSince1970 + 1_800, // evenPace = 90% -> score -10
        ]
        store.refreshAll(directory: "/tmp", force: true, now: now)
        let allFull = ImplementationRouting.decide(
            usage: store, models: ["openai-codex:c", "antigravity:d"], reserve: 20, now: now)
        #expect(allFull == nil)
        // Falls back to an unmeasured candidate only when no measured candidate is eligible.
        let withFallback = ImplementationRouting.decide(
            usage: store, models: ["openai-codex:c", "google:b"], reserve: 20, now: now)
        #expect(withFallback?.routes["claude"] == "google:b")

        // The reserve protects workers too: a worker with more headroom than the lead but
        // inside its own reserve (85% used, reserve 20) is never chosen.
        usedByProvider = ["claude": 100, "openai-codex": 85, "antigravity": 85]
        resetByProvider = [
            "claude": halfFiveHour,
            "openai-codex": now.timeIntervalSince1970 + 600, // evenPace ≈ 97% -> score ≈ 12
            "antigravity": now.timeIntervalSince1970 + 600,
        ]
        store.refreshAll(directory: "/tmp", force: true, now: now)
        let inReserve = ImplementationRouting.decide(
            usage: store, models: ["openai-codex:c", "antigravity:d"], reserve: 20, now: now)
        #expect(inReserve?.routes["claude"] == nil)
    }

    @Test @MainActor func autoHysteresisHoldsRouteUntilClearlyClear() throws {
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        var claudeUsed = 80
        var claudeReset: Double? = nil
        let store = UsageStore(cacheDefaults: nil, profileResolver: { _ in Profile.defaultID }) { provider, _, done in
            let window: UsageWindow
            if provider == "claude" {
                window = UsageWindow(key: "5h", label: "5h", usedPercent: claudeUsed, resetAt: claudeReset)
            } else {
                window = UsageWindow(key: "5h", label: "5h", usedPercent: 10)
            }
            done(.success(ProviderUsage(provider: provider, windows: [window], groups: nil)))
        }
        let models = ["antigravity:d"]

        // Reserve hysteresis (reserve = 20 -> trigger at 80, clear strictly under 75).
        store.refreshAll(directory: "/tmp", force: true, now: t0)
        let initial = try #require(ImplementationRouting.decide(
            usage: store, models: models, reserve: 20, now: t0))
        #expect(initial.routes == ["claude": "antigravity:d"])
        #expect(initial.updatedAt == t0.timeIntervalSince1970)

        // Just below trigger (79% and boundary 75%): stays routed with previous, nil without it.
        for heldUsed in [79, 75] {
            claudeUsed = heldUsed
            store.refreshAll(directory: "/tmp", force: true, now: t0)
            #expect(ImplementationRouting.decide(usage: store, models: models, reserve: 20, now: t0) == nil)
            let held = ImplementationRouting.decide(
                usage: store, models: models, reserve: 20, now: t0.addingTimeInterval(60), previous: initial)
            #expect(held?.routes == ["claude": "antigravity:d"])
            // Re-reading cached usage never renews updatedAt.
            #expect(held?.updatedAt == t0.timeIntervalSince1970)
        }

        // Clearly clear (74% < 100 - 20 - 5): drops route.
        claudeUsed = 74
        store.refreshAll(directory: "/tmp", force: true, now: t0)
        #expect(ImplementationRouting.decide(
            usage: store, models: models, reserve: 20, now: t0, previous: initial) == nil)

        // Pace hysteresis (evenPace = 50%, overMargin = 5 -> trigger at 55%, clear at <= 52%).
        claudeReset = t0.timeIntervalSince1970 + 9_000
        claudeUsed = 55
        store.refreshAll(directory: "/tmp", force: true, now: t0)
        let paceInitial = try #require(ImplementationRouting.decide(
            usage: store, models: models, reserve: 20, now: t0))
        #expect(paceInitial.routes == ["claude": "antigravity:d"])

        for heldUsed in [54, 53] {
            claudeUsed = heldUsed
            store.refreshAll(directory: "/tmp", force: true, now: t0)
            #expect(ImplementationRouting.decide(usage: store, models: models, reserve: 20, now: t0) == nil)
            let held = ImplementationRouting.decide(
                usage: store, models: models, reserve: 20, now: t0, previous: paceInitial)
            #expect(held?.routes == ["claude": "antigravity:d"])
        }

        claudeUsed = 52
        store.refreshAll(directory: "/tmp", force: true, now: t0)
        #expect(ImplementationRouting.decide(
            usage: store, models: models, reserve: 20, now: t0, previous: paceInitial) == nil)
    }

    @Test @MainActor func autoWorkerStickinessRespectsTenPointMargin() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let halfFiveHour = now.timeIntervalSince1970 + 9_000 // evenPace = 50%
        var usedByProvider: [String: Int] = ["claude": 90, "openai-codex": 30, "antigravity": 21]
        let store = UsageStore(cacheDefaults: nil, profileResolver: { _ in Profile.defaultID }) { provider, _, done in
            let window = UsageWindow(
                key: "5h", label: "5h", usedPercent: usedByProvider[provider] ?? 0, resetAt: halfFiveHour)
            done(.success(ProviderUsage(provider: provider, windows: [window], groups: nil)))
        }
        let models = ["openai-codex:c", "antigravity:d"]
        let previous = ImplementationRouting.Decision(
            routes: ["claude": "openai-codex:c"], updatedAt: now.timeIntervalSince1970)

        // Challenger beats previous by 9 points (+29 vs +20): previous stays sticky.
        store.refreshAll(directory: "/tmp", force: true, now: now)
        #expect(ImplementationRouting.decide(
            usage: store, models: models, reserve: 20, now: now)?.routes == ["claude": "antigravity:d"])
        #expect(ImplementationRouting.decide(
            usage: store, models: models, reserve: 20, now: now, previous: previous)?.routes == ["claude": "openai-codex:c"])

        // Challenger beats previous by 10 points (+30 vs +20): switches to challenger.
        usedByProvider["antigravity"] = 20
        store.refreshAll(directory: "/tmp", force: true, now: now)
        #expect(ImplementationRouting.decide(
            usage: store, models: models, reserve: 20, now: now, previous: previous)?.routes == ["claude": "antigravity:d"])

        // Previous worker hitting limit stops being eligible and switches immediately.
        usedByProvider["openai-codex"] = 100
        // Antigravity at 70% stays outside its reserve (score -20 vs the lead's -40).
        usedByProvider["antigravity"] = 70
        store.refreshAll(directory: "/tmp", force: true, now: now)
        #expect(ImplementationRouting.decide(
            usage: store, models: models, reserve: 20, now: now, previous: previous)?.routes["claude"] == "antigravity:d")
    }

    @Test @MainActor func backgroundProfileSyncRefreshesInactiveProfilesWithoutSwitchingActiveProfile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let routing = ImplementationRouting(directory: dir)
        routing.models = ["antigravity:d", "claude:a"]
        routing.mode = "auto"

        let other = UUID()
        var calls: [(provider: String, directory: String, profile: UUID)] = []
        let store = UsageStore(
            routing: { routing },
            ttl: 300,
            cacheDefaults: nil,
            profileResolver: { $0 == "/other" ? other : Profile.defaultID },
            profileFetcher: { provider, directory, profileID, done in
                calls.append((provider, directory, profileID))
                let used = (profileID == other && provider == "openai-codex") ? 100 : 10
                done(.success(ProviderUsage(
                    provider: provider,
                    windows: [UsageWindow(key: "5h", label: "5h", usedPercent: used)],
                    groups: nil)))
            }
        )

        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        // A drawer-only profile must not acquire routes, even with an exhausted lead.
        let earlier = t0.addingTimeInterval(-600)
        store.refreshDrawer(profileID: other, directory: "/default", now: earlier)
        #expect(routing.workerRoute(for: "openai-codex:a", profileID: other, now: earlier) == nil)

        // Use claude in default, openai-codex in other, then focus back on default.
        store.refreshIfNeeded(forModel: "claude:a", directory: "/default", now: t0)
        store.refreshIfNeeded(forModel: "openai-codex:c", directory: "/other", now: t0)
        store.refreshIfNeeded(forModel: "claude:a", directory: "/default", now: t0.addingTimeInterval(1))
        #expect(store.activeProfileID == Profile.defaultID)
        calls.removeAll()

        // First routing tick within TTL: fetches missing worker providers for both profiles,
        // skips already-fresh lead providers, and never changes activeProfileID.
        let t1 = t0.addingTimeInterval(100)
        routing.tick(now: t1)
        #expect(store.activeProfileID == Profile.defaultID)
        #expect(calls.contains { $0.provider == "antigravity" && $0.directory == "/default" && $0.profile == Profile.defaultID })
        #expect(!calls.contains { $0.provider == "claude" && $0.profile == Profile.defaultID })
        #expect(calls.contains { $0.provider == "antigravity" && $0.directory == "/other" && $0.profile == other })
        #expect(calls.contains { $0.provider == "claude" && $0.directory == "/other" && $0.profile == other })
        #expect(!calls.contains { $0.provider == "openai-codex" && $0.profile == other })
        calls.removeAll()

        // Tick while all providers are still within 300 s TTL performs zero fetches.
        routing.tick(now: t0.addingTimeInterval(200))
        #expect(calls.isEmpty)

        // Tick past t0 + 300 refreshes the expired lead providers for both active and background profiles.
        let t2 = t0.addingTimeInterval(301)
        routing.tick(now: t2)
        #expect(store.activeProfileID == Profile.defaultID)
        #expect(calls.contains { $0.provider == "claude" && $0.directory == "/default" && $0.profile == Profile.defaultID })
        #expect(calls.contains { $0.provider == "openai-codex" && $0.directory == "/other" && $0.profile == other })
        #expect(!calls.contains { $0.provider == "antigravity" })

        // Background profile's routing decision was recomputed from the refreshed syncs.
        let file = dir.appendingPathComponent("implementation-routing.json")
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let profiles = try #require(root["profiles"] as? [String: [String: Any]])
        let otherDecision = try #require(profiles[other.uuidString.lowercased()])
        #expect(otherDecision["routes"] as? [String: String] == ["openai-codex": "antigravity:d"])
        #expect(routing.workerRoute(for: "openai-codex:a", profileID: other, now: t2) == "antigravity:d")
        #expect(routing.workerRoute(for: "openai-codex:a", profileID: Profile.defaultID, now: t2) == nil)
        #expect(routing.workerRoute(for: "claude:a", profileID: other, now: t2) == nil)
        #expect(routing.workerRoute(for: "openai-codex:a", profileID: other, now: t2.addingTimeInterval(901)) == nil)
        // Oldest underlying sync for other's route is antigravity (t1) vs openai-codex (t2) -> t1.
        #expect(otherDecision["updated_at"] as? Double == t1.timeIntervalSince1970)
        calls.removeAll()

        // An hour after any lead was used, unattended routing stops syncing those profiles.
        routing.tick(now: t0.addingTimeInterval(UsageStore.routingActivityWindow + 400))
        #expect(calls.isEmpty)
    }
}
