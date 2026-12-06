import Foundation
import SQLite3

/// Read-only view of pcode's local usage ledger (`$XDG_STATE_HOME/pcode/usage_ledger.sqlite3`,
/// written by `pcode.usage_ledger` after every model response).
///
/// The usage store sums the estimated API cost a profile has run up with a provider since a
/// point in time, so the titlebar pill can move between quota syncs without spawning a process.
struct PCodeUsageLedger: Sendable {
    let path: String

    /// Mirrors `pcode.usage_ledger.ledger_path()`: `$PCODE_USAGE_LEDGER`, else the XDG state dir.
    static func defaultPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let override = environment["PCODE_USAGE_LEDGER"]?.trimmingCharacters(in: .whitespaces),
           !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        let state = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        return (state as NSString).appendingPathComponent("pcode/usage_ledger.sqlite3")
    }

    /// A read-only connection for a batch of queries, or nil when the ledger is missing or unreadable.
    func open() -> Connection? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db
        else {
            sqlite3_close(db)
            return nil
        }
        // WAL readers never wait on writers; this only covers a checkpoint or schema change.
        sqlite3_busy_timeout(db, 50)
        return Connection(db: db)
    }

    final class Connection {
        private let db: OpaquePointer

        fileprivate init(db: OpaquePointer) {
            self.db = db
        }

        deinit {
            sqlite3_close(db)
        }

        /// Summed `api_cost_usd` for `profileID` on `provider` with `start <= ts <= end`, limited
        /// to one Antigravity quota group when `group` is set. Unpriced rows count as zero.
        /// Returns 0 when nothing matches and nil when the query fails.
        func cost(profileID: UUID, provider: String, from start: Double, to end: Double, group: String? = nil) -> Double? {
            PCodeUsageLedger.cost(db: db, profileID: profileID, provider: provider, from: start, to: end, group: group)
        }

        /// Highest `usage_events.id` in the ledger (O(1) via primary-key B-tree), or nil on error.
        /// Lets the store skip rescanning all-time totals when no new rows have been written.
        func maxEventID() -> Int64? {
            PCodeUsageLedger.maxEventID(db: db)
        }

        /// All-time estimated API value across subscription providers for `profileID`, mirroring
        /// `pcode.usage.total_usage_summary`. Returns nil when the one-time full backfill hasn't
        /// run yet (so the caller falls back to Python to perform it) or when the query fails.
        func totalCost(profileID: UUID) -> PCodeUsageTotal? {
            PCodeUsageLedger.totalCost(db: db, profileID: profileID)
        }
    }

    private static let fullBackfillMetaKey = "backfill_v2_all"

    private static func maxEventID(db: OpaquePointer) -> Int64? {
        var stmt: OpaquePointer?
        let sql = "SELECT COALESCE(MAX(id), 0) FROM usage_events"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(stmt, 0)
    }

    private static func isFullyBackfilled(db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        let sql = "SELECT 1 FROM meta WHERE key = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return false
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, fullBackfillMetaKey, -1, transient)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private static func totalCost(db: OpaquePointer, profileID: UUID) -> PCodeUsageTotal? {
        guard isFullyBackfilled(db: db) else { return nil }
        let sql = """
            SELECT
                provider,
                COALESCE(SUM(CASE WHEN api_cost_usd IS NOT NULL THEN api_cost_usd ELSE 0.0 END), 0.0),
                SUM(CASE WHEN api_cost_usd IS NOT NULL THEN 1 ELSE 0 END),
                SUM(CASE WHEN api_cost_usd IS NULL THEN 1 ELSE 0 END),
                MIN(ts)
            FROM usage_events
            WHERE profile_id = ? AND provider IN ('claude', 'openai-codex', 'antigravity')
            GROUP BY provider
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, profileID.uuidString.uppercased(), -1, transient)

        var totalUSD = 0.0
        var priced = 0
        var unpriced = 0
        var sinceTS: Double?
        var byProvider: [String: Double] = [:]

        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { return nil }
            guard let rawProvider = sqlite3_column_text(stmt, 0) else { continue }
            let provider = String(cString: rawProvider)
            let usd = sqlite3_column_double(stmt, 1)
            let pPriced = Int(sqlite3_column_int64(stmt, 2))
            let pUnpriced = Int(sqlite3_column_int64(stmt, 3))
            priced += pPriced
            unpriced += pUnpriced
            if usd.isFinite && usd > 0 {
                totalUSD += usd
                byProvider[provider] = max(0.0001, (usd * 10_000).rounded() / 10_000)
            }
            if sqlite3_column_type(stmt, 4) != SQLITE_NULL {
                let ts = sqlite3_column_double(stmt, 4)
                if ts.isFinite {
                    sinceTS = sinceTS.map { min($0, ts) } ?? ts
                }
            }
        }

        guard priced > 0 && totalUSD.isFinite && totalUSD > 0 else {
            return PCodeUsageTotal(apiEquivalentUSD: 0)
        }
        return PCodeUsageTotal(
            apiEquivalentUSD: max(0.0001, (totalUSD * 10_000).rounded() / 10_000),
            apiEquivalentPartial: unpriced > 0 ? true : nil,
            since: sinceTS.map { ($0 * 1_000).rounded() / 1_000 },
            byProvider: byProvider.isEmpty ? nil : byProvider)
    }

    private static func cost(
        db: OpaquePointer,
        profileID: UUID,
        provider: String,
        from start: Double,
        to end: Double,
        group: String?
    ) -> Double? {
        let filtersByGroup = provider == "antigravity" && !(group ?? "").isEmpty
        let sql = filtersByGroup
            ? "SELECT model, api_cost_usd FROM usage_events WHERE profile_id = ? AND provider = ? AND ts >= ? AND ts <= ?"
            : "SELECT COALESCE(SUM(api_cost_usd), 0.0) FROM usage_events WHERE profile_id = ? AND provider = ? AND ts >= ? AND ts <= ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        // SQLITE_TRANSIENT: SQLite copies the bound strings before these temporaries go away.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, profileID.uuidString.uppercased(), -1, transient)
        sqlite3_bind_text(stmt, 2, provider, -1, transient)
        sqlite3_bind_double(stmt, 3, start)
        sqlite3_bind_double(stmt, 4, end)

        var total = 0.0
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { return nil }
            if filtersByGroup {
                guard sqlite3_column_type(stmt, 1) != SQLITE_NULL,
                      let raw = sqlite3_column_text(stmt, 0),
                      Self.model(String(cString: raw), matchesGroup: group)
                else { continue }
                total += sqlite3_column_double(stmt, 1)
            } else {
                total += sqlite3_column_double(stmt, 0)
            }
        }
        return total.isFinite ? total : nil
    }

    /// Mirrors `pcode.usage_ledger.model_matches_group`: Antigravity bills Gemini separately
    /// from Claude / GPT models.
    static func model(_ model: String, matchesGroup group: String?) -> Bool {
        guard let group, !group.isEmpty else { return true }
        let groupName = group.lowercased()
        let name = normalizedModelName(model).lowercased()
        let wantsClaudeGPT = groupName.contains("claude") || groupName.contains("gpt")
        let wantsGemini = groupName.contains("gemini")
        if wantsClaudeGPT && !wantsGemini {
            return name.contains("claude") || name.range(of: openAIFamilyPattern, options: .regularExpression) != nil
        }
        if wantsGemini && !wantsClaudeGPT {
            return name.contains("gemini")
        }
        return true
    }

    private static let openAIFamilyPattern = #"(?:^|[-_/])(?:gpt|o1|o3|o4|codex)(?:[-_.\d]|$)"#

    /// Strips a `provider:` prefix and trailing `[1m]` / `+effort` qualifiers.
    static func normalizedModelName(_ model: String) -> String {
        var cleaned = model.trimmingCharacters(in: .whitespaces)
        if let colon = cleaned.firstIndex(of: ":") {
            cleaned = String(cleaned[cleaned.index(after: colon)...])
        }
        if let suffix = cleaned.range(of: #"(?:\[[^\]]*\]|\+[^\s]+)+$"#, options: .regularExpression) {
            cleaned.removeSubrange(suffix)
        }
        return cleaned.trimmingCharacters(in: .whitespaces)
    }
}
