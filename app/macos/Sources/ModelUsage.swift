import Foundation

/// The models used most of late, from the file pcode keeps (`pcode.model_usage`, which
/// explains its format). Read each time a picker opens: it is a few hundred bytes.
enum ModelUsage {
    struct Entry: Decodable {
        /// When the entry's use will have faded to one: later is used more.
        let score: Double
        let last: Double
    }

    // As `pcode.model_usage` has them.
    static let forgetAfter: TimeInterval = 4 * 3 * 24 * 3600
    static let limit = 5
    static let latest = 2

    static func path(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let state = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        return (state as NSString).appendingPathComponent("pcode/model-usage.json")
    }

    static func frequent(among models: [String], file: String = path(), now: Date = Date()) -> [String] {
        guard let data = FileManager.default.contents(atPath: file),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [] }
        return frequent(among: models, entries: entries, now: now.timeIntervalSince1970)
    }

    /// The best `limit` of `models`, best first, always with the ones used last: those are
    /// what someone switching back and forth wants.
    static func frequent(among models: [String], entries: [String: Entry], now: TimeInterval) -> [String] {
        let offered = Set(models)
        let used = entries.filter { offered.contains($0.key) && now - $0.value.score < forgetAfter }
        let byScore = used.keys.sorted { used[$0]!.score > used[$1]!.score }
        let last = used.keys.sorted { used[$0]!.last > used[$1]!.last }.prefix(latest)
        let others = byScore.filter { !last.contains($0) }.prefix(limit - last.count)
        let chosen = Set(last).union(others)
        return byScore.filter(chosen.contains)
    }
}
