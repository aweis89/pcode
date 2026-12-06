import Foundation
import SQLite3
import Testing
@testable import Ghostty

/// Projecting quota windows from the local usage ledger between real syncs.
struct PCodeUsageEstimateTests {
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

        func markBackfilled() {
            exec("INSERT OR REPLACE INTO meta (key, value) VALUES ('backfill_v2_all', '1700000000');")
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
        }

        var ledger: PCodeUsageLedger { PCodeUsageLedger(path: path) }

        func add(
            ts: Double,
            cost: Double?,
            provider: String = "claude",
            model: String = "claude-sonnet-4-6",
            profile: UUID = PCodeProfile.defaultID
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
        #expect(connection.cost(profileID: PCodeProfile.defaultID, provider: "claude", from: 150, to: 300) == 6.5)
        #expect(connection.cost(profileID: PCodeProfile.defaultID, provider: "claude", from: 400, to: 500) == 0)
        #expect(connection.cost(profileID: other, provider: "claude", from: 0, to: 500) == 16.0)
        #expect(PCodeUsageLedger(path: scratch.path + ".missing").open() == nil)
    }

    @Test func ledgerSplitsAntigravityGroups() throws {
        let scratch = ScratchLedger()
        scratch.add(ts: 100, cost: 1.0, provider: "antigravity", model: "antigravity:gemini-3-pro")
        scratch.add(ts: 100, cost: 2.0, provider: "antigravity", model: "claude-opus-4-6[1m]")
        scratch.add(ts: 100, cost: 4.0, provider: "antigravity", model: "gpt-5.2+high")
        let connection = try #require(scratch.ledger.open())
        let id = PCodeProfile.defaultID
        #expect(connection.cost(profileID: id, provider: "antigravity", from: 0, to: 200, group: "Gemini") == 1.0)
        #expect(connection.cost(profileID: id, provider: "antigravity", from: 0, to: 200, group: "Claude / GPT") == 6.0)
        #expect(connection.cost(profileID: id, provider: "antigravity", from: 0, to: 200) == 7.0)
        #expect(PCodeUsageLedger.normalizedModelName("claude:claude-opus-4-6[1m]+high") == "claude-opus-4-6")
    }

    @Test func ledgerDefaultPathFollowsPythonResolution() {
        #expect(PCodeUsageLedger.defaultPath(environment: ["PCODE_USAGE_LEDGER": "/x/l.sqlite3"]) == "/x/l.sqlite3")
        #expect(PCodeUsageLedger.defaultPath(environment: ["XDG_STATE_HOME": "/s"]) == "/s/pcode/usage_ledger.sqlite3")
    }

    @Test func baselineLearnsTheSmallerRate() {
        // First sync: 20% for $10 of pcode spend gives 2 points per dollar.
        let first = PCodeUsageBaseline.synced(percent: 20, resetAt: 10_000, cost: 10, previous: nil)
        #expect(first.rate == 2)
        #expect(first.estimate(cost: 10) == nil)
        #expect(first.estimate(cost: 13) == 26)
        #expect(first.estimate(cost: 1_000) == 100)

        // Next sync: +2 points for +$4 is 0.5/$, lower than the window's 22/14, so it wins.
        let second = PCodeUsageBaseline.synced(percent: 22, resetAt: 10_000, cost: 14, previous: first)
        #expect(second.rate == 0.5)

        // A flat percentage over real spend still lowers the rate.
        let flat = PCodeUsageBaseline.synced(percent: 22, resetAt: 10_000, cost: 15, previous: second)
        #expect(flat.rate == 0.5)

        // A new window with nothing to learn from keeps the last rate.
        let fresh = PCodeUsageBaseline.synced(percent: 0, resetAt: 30_000, cost: 0, previous: second)
        #expect(fresh.rate == 0.5)
        #expect(fresh.estimate(cost: 4) == 2)

        // No rate yet: no estimate.
        let unknown = PCodeUsageBaseline.synced(percent: 1, resetAt: 10_000, cost: 0.01, previous: nil)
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
        let store = PCodeUsageStore(
            ttl: 300,
            syncCooldown: 60,
            cacheDefaults: nil,
            ledger: scratch.ledger
        ) { provider, _, done in
            fetches += 1
            done(.success(PCodeProviderUsage(
                provider: provider,
                windows: [PCodeUsageWindow(key: "5h", label: "5h", usedPercent: percent, resetAt: reset)])))
        }
        let model = "claude:claude-sonnet"

        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0)
        #expect(fetches == 1)
        #expect(store.windows(forModel: model).map(\.usedPercent) == [20])
        #expect(store.windows(forModel: model).first?.isEstimated == false)

        // $2 more pcode spend at 2 points per dollar: the pill moves to ~24% with no fetch.
        scratch.add(ts: t0.timeIntervalSince1970 + 30, cost: 2)
        store.refreshIfNeeded(forModel: model, directory: "/tmp", afterTurn: true, now: t0.addingTimeInterval(40))
        #expect(fetches == 1)
        let window = try #require(store.windows(forModel: model).first)
        #expect(window.usedPercent == 24)
        #expect(window.syncedPercent == 20)
        #expect(window.titleBarValue(verbose: true) == "~24%")
        #expect(window.apiEquivalentUSD == 12)
        #expect(window.rowTooltip(now: t0.addingTimeInterval(40)).contains("last sync (20%)"))
        #expect(store.usageByProvider["claude"]?.windows.first?.usedPercent == 20)
        #expect(store.usageByProvider["claude"]?.windows.first?.titleBarValue(verbose: true) == "20%")

        // Drifting 10+ points from the sync asks for a real one, but only after syncCooldown.
        scratch.add(ts: t0.timeIntervalSince1970 + 45, cost: 3)
        store.refreshIfNeeded(forModel: model, directory: "/tmp", afterTurn: true, now: t0.addingTimeInterval(50))
        #expect(store.windows(forModel: model).first?.usedPercent == 30)
        #expect(fetches == 1)
        percent = 27
        store.refreshIfNeeded(forModel: model, directory: "/tmp", afterTurn: true, now: t0.addingTimeInterval(70))
        #expect(fetches == 2)
        // The real value replaces the estimate until more spend arrives.
        #expect(store.windows(forModel: model).map(\.usedPercent) == [27])
        #expect(store.windows(forModel: model).first?.isEstimated == false)
    }

    @Test func ledgerReadsAllTimeTotalOnceBackfilled() throws {
        let scratch = ScratchLedger()
        scratch.add(ts: 1_700_000_100, cost: 12.5, provider: "claude")
        scratch.add(ts: 1_700_000_200, cost: nil, provider: "claude")
        scratch.add(ts: 1_700_000_300, cost: 3.25, provider: "openai-codex")
        let connection = try #require(scratch.ledger.open())
        // Without backfill_v2_all, returns nil so the store falls back to Python.
        #expect(connection.totalCost(profileID: PCodeProfile.defaultID) == nil)

        scratch.markBackfilled()
        let total = try #require(connection.totalCost(profileID: PCodeProfile.defaultID))
        #expect(total.apiEquivalentUSD == 15.75)
        #expect(total.apiEquivalentPartial == true)
        #expect(total.since == 1_700_000_100)
        #expect(total.byProvider == ["claude": 12.5, "openai-codex": 3.25])

        // Profile with no rows returns zero rather than nil.
        let empty = try #require(connection.totalCost(profileID: UUID()))
        #expect(empty.apiEquivalentUSD == 0)
        #expect(empty.hasCost == false)
    }

    @Test @MainActor func baselinesSurviveReloadAndClearOnAccountSwitch() throws {
        let scratch = ScratchLedger()
        scratch.markBackfilled()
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
            PCodeUsageStore(
                ttl: 300,
                syncCooldown: 60,
                cacheDefaults: defaults,
                cacheKey: "cache",
                ledger: scratch.ledger
            ) { provider, _, done in
                done(.success(PCodeProviderUsage(
                    provider: provider,
                    windows: [PCodeUsageWindow(key: "5h", label: "5h", usedPercent: percent, resetAt: reset)],
                    email: email)))
            }
        }
        let model = "claude:claude-sonnet"
        let first = makeStore()
        first.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0)
        // All-time total was also read directly from SQLite.
        #expect(first.totalUsage?.apiEquivalentUSD == 10)

        // Reloaded store immediately projects from persisted baseline without refetching.
        scratch.add(ts: t0.timeIntervalSince1970 + 30, cost: 2)
        let reloaded = makeStore()
        reloaded.refreshIfNeeded(forModel: model, directory: "/tmp", afterTurn: true, now: t0.addingTimeInterval(40))
        #expect(reloaded.windows(forModel: model).first?.usedPercent == 24)
        #expect(reloaded.windows(forModel: model).first?.isEstimated == true)
        #expect(reloaded.totalUsage?.apiEquivalentUSD == 12)

        // Switching accounts clears the old baseline so the old rate doesn't carry over.
        email = "b@example.com"
        percent = 1
        reloaded.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(100))
        scratch.add(ts: t0.timeIntervalSince1970 + 110, cost: 2)
        reloaded.refreshIfNeeded(forModel: model, directory: "/tmp", afterTurn: true, now: t0.addingTimeInterval(120))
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
        let store = PCodeUsageStore(
            ttl: 300,
            syncCooldown: 60,
            cacheDefaults: nil,
            ledger: scratch.ledger
        ) { provider, _, done in
            fetches += 1
            done(.success(PCodeProviderUsage(
                provider: provider,
                windows: [PCodeUsageWindow(key: "5h", label: "5h", usedPercent: percent, resetAt: currentReset)])))
        }
        let model = "claude:claude-sonnet"

        store.refreshIfNeeded(forModel: model, directory: "/tmp", now: t0)
        #expect(fetches == 1)

        // +$2 at 2 pts/$ pushes estimate from 24% to 28% (crossing minimumUsed & >5 pts over 20% pace).
        // Even though drift is only 4 pts (< 10) and well below 80%, crossing into `.over` triggers a sync.
        scratch.add(ts: t0.timeIntervalSince1970 + 65, cost: 2)
        percent = 28
        store.refreshIfNeeded(forModel: model, directory: "/tmp", afterTurn: true, now: t0.addingTimeInterval(70))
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
}
