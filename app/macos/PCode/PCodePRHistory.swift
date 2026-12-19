import Foundation

/// Only construct links from a checked identity, never from transcript text.
struct PCodePastPR: Identifiable, Equatable, Sendable {
    let sessionID: String
    let label: String
    let project: String
    let repo: String
    let number: Int
    let recorded: Date
    let url: URL
    var id: String { "\(repo.lowercased())#\(number)" }

    struct CheckID: Hashable, Sendable {
        let project: String
        let id: String
    }
    var checkID: CheckID { CheckID(project: project, id: id) }

    struct Receipt: Decodable, Sendable {
        let sessionID: String
        let project: String
        let repo: String
        let number: Int
        let recordedAt: String
    }

    init?(_ receipt: Receipt, session: PCodeSessionInfo) {
        let parts = receipt.repo.split(separator: "/", omittingEmptySubsequences: false)
        guard receipt.sessionID == session.id, receipt.project.hasPrefix("/"),
              PCodeWorkspace.normalizePath(receipt.project) == session.normalizedProjectPath,
              parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
              parts[0].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
              parts[1] != ".", parts[1] != "..",
              parts[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) }),
              receipt.number > 0, let date = PCodeWorkspace.parseISO8601(receipt.recordedAt),
              let url = URL(string: "https://github.com/\(receipt.repo)/pull/\(receipt.number)") else { return nil }
        sessionID = session.id
        label = session.label
        project = session.normalizedProjectPath
        repo = receipt.repo
        number = receipt.number
        recorded = date
        self.url = url
    }

    static func liveID(_ work: PCodeWorkSnapshot) -> String? {
        guard let path = work.prURL?.pathComponents, path.count == 5, path[3] == "pull",
              work.number > 0, path[4] == String(work.number) else { return nil }
        return "\(path[1])/\(path[2])#\(work.number)".lowercased()
    }

    struct Status: Decodable, Equatable, Sendable {
        enum State: String, Decodable, Sendable { case open = "OPEN", merged = "MERGED", closed = "CLOSED" }
        let repo: String
        let number: Int
        let state: State
        let isDraft: Bool
        let title: String
        let branch: String
        let base: String
        var label: String { state == .open && isDraft ? "Draft" : state.rawValue.capitalized }
    }

    enum Check: Equatable, Sendable {
        case untrusted, unavailable, live(Status)
        var status: Status? {
            if case .live(let status) = self { return status }
            return nil
        }

        var isSavedLink: Bool {
            if case .untrusted = self { return true }
            return false
        }

        var label: String {
            switch self {
            case .untrusted: return "Saved link"
            case .unavailable: return "Status unavailable"
            case .live(let status): return status.label
            }
        }
    }
}

/// One command at a time, even across overlapping presentations. Cache successful
/// local reads (including empty ones), but never persist a trust decision or status.
actor PCodePRHistory {
    static let shared = PCodePRHistory()
    typealias Run = @Sendable ([String], String) -> (status: Int32, output: String)
    private let run: Run
    private let trusted: @Sendable (String) -> Bool
    private struct Entry {
        let updated: String
        let project: String
        let config: PCodeJournalStamp?
        var receipts: [PCodePastPR.Receipt] = []
    }
    private var cache: [String: Entry] = [:]

    init(run: @escaping Run = { PCodeNativeCommands.runPcode($0, directory: $1, timeout: 60) },
         trusted: @escaping @Sendable (String) -> Bool = { PCodeFolderTrust.shared.isTrusted($0) }) {
        self.run = run
        self.trusted = trusted
    }

    struct Progress: Sendable {
        var rows: [PCodePastPR] = []
        var remaining = 0
        var failed = false
    }

    private static func isEligible(_ session: PCodeSessionInfo) -> Bool {
        session.status == "complete" && !session.isArchived && session.forkedFrom == nil &&
            !session.id.hasPrefix("-") && PCode.valid(session.id, length: 1...64)
    }

    private static func gitConfigStamp(for project: String) -> PCodeJournalStamp? {
        guard project.hasPrefix("/") else { return nil }
        var info = stat()
        let git = project + "/.git"
        guard lstat(git, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return PCodeJournalStamp(path: git + "/config")
    }

    /// Look up past PR receipts for a single session without evicting other sessions from the
    /// shared cache (used by the session Results view).
    func scan(session: PCodeSessionInfo) async -> (rows: [PCodePastPR], failed: Bool) {
        guard !Task.isCancelled, Self.isEligible(session) else { return ([], false) }
        let config = Self.gitConfigStamp(for: session.normalizedProjectPath)
        let entry: Entry
        if let cached = cache[session.id],
           cached.updated == session.updated,
           cached.project == session.normalizedProjectPath,
           cached.config == config {
            entry = cached
        } else {
            let result = run(["--pr-history", session.id], NSHomeDirectory())
            guard !Task.isCancelled else { return ([], false) }
            guard result.status == 0 else { return ([], true) }
            var loaded = Entry(updated: session.updated, project: session.normalizedProjectPath, config: config)
            let decoder = JSONDecoder()
            for line in result.output.split(separator: "\n") {
                if let receipt = try? decoder.decode(PCodePastPR.Receipt.self, from: Data(line.utf8)),
                   receipt.sessionID == session.id {
                    loaded.receipts.append(receipt)
                }
            }
            cache[session.id] = loaded
            entry = loaded
        }
        var found: [String: PCodePastPR] = [:]
        for receipt in entry.receipts {
            guard let row = PCodePastPR(receipt, session: session) else { continue }
            if let old = found[row.id], old.recorded <= row.recorded { continue }
            found[row.id] = row
        }
        let rows = found.values.sorted { $0.recorded == $1.recorded ? $0.id < $1.id : $0.recorded > $1.recorded }
        return (rows, false)
    }

    func scan(_ history: [PCodeSessionInfo], hidden: Set<String>, excluded: Set<String>,
              publish: @MainActor @Sendable (Progress) -> Void) async {
        guard !Task.isCancelled else { return }
        let sessions = history.filter {
            Self.isEligible($0) && !hidden.contains($0.normalizedProjectPath) && !excluded.contains($0.id)
        }
        // Local discovery also depends on the current origin. Check each checkout
        // once per scan, so restoring it or changing origin invalidates both hits
        // and misses without rereading every transcript on a status refresh.
        var configs: [String: PCodeJournalStamp] = [:]
        for project in Set(sessions.map(\.normalizedProjectPath)) {
            if let stamp = Self.gitConfigStamp(for: project) {
                configs[project] = stamp
            }
        }
        let ids = Set(sessions.map(\.id))
        cache = cache.filter { ids.contains($0.key) }
        var found: [String: PCodePastPR] = [:]
        func collect(_ session: PCodeSessionInfo, _ entry: Entry) {
            for receipt in entry.receipts {
                guard let row = PCodePastPR(receipt, session: session) else { continue }
                if let old = found[row.id], old.recorded <= row.recorded { continue }
                found[row.id] = row
            }
        }
        var pending = sessions.filter { session in
            guard let entry = cache[session.id], entry.updated == session.updated,
                  entry.project == session.normalizedProjectPath, entry.config == configs[entry.project] else { return true }
            collect(session, entry)
            return false
        }[...]
        var failed = false
        while !Task.isCancelled {
            let rows = found.values.sorted { $0.recorded == $1.recorded ? $0.id < $1.id : $0.recorded > $1.recorded }
            await publish(Progress(rows: rows, remaining: pending.count, failed: failed))
            guard !pending.isEmpty, !Task.isCancelled else { return }
            let batch = pending.prefix(512)
            pending = pending.dropFirst(batch.count)
            let result = run(["--pr-history"] + batch.map(\.id), NSHomeDirectory())
            guard result.status == 0 else { failed = true; continue }
            var entries = Dictionary(uniqueKeysWithValues: batch.map {
                ($0.id, Entry(updated: $0.updated, project: $0.normalizedProjectPath, config: configs[$0.normalizedProjectPath]))
            })
            let decoder = JSONDecoder()
            for line in result.output.split(separator: "\n") {
                if let receipt = try? decoder.decode(PCodePastPR.Receipt.self, from: Data(line.utf8)) {
                    entries[receipt.sessionID]?.receipts.append(receipt)
                }
            }
            cache.merge(entries) { _, new in new }
            for session in batch {
                if let entry = entries[session.id] { collect(session, entry) }
            }
        }
    }

    func check(_ rows: [PCodePastPR], current: @MainActor @Sendable () -> Bool = { true },
               publish: @MainActor @Sendable ([PCodePastPR.CheckID: PCodePastPR.Check]) -> Void) async {
        struct Group: Hashable { let project: String; let repo: String }
        let groups = Dictionary(grouping: rows) { Group(project: $0.project, repo: $0.repo.lowercased()) }
        for (group, links) in groups {
            for start in stride(from: 0, to: links.count, by: 50) {
                guard !Task.isCancelled else { return }
                let batch = links[start...].prefix(50)
                let numbers = Set(batch.map(\.number))
                let saved = Dictionary(uniqueKeysWithValues: batch.map { ($0.checkID, PCodePastPR.Check.untrusted) })
                guard trusted(group.project) else { await publish(saved); continue }
                guard await current(), !Task.isCancelled else { return }
                let args = ["--pr-history-status", group.project, group.repo] + batch.map { String($0.number) }
                let result = run(args, group.project)
                guard !Task.isCancelled else { return }
                var checks = saved.mapValues { _ in PCodePastPR.Check.unavailable }
                if result.status == 0 {
                    let decoder = JSONDecoder()
                    for line in result.output.split(separator: "\n") {
                        guard let status = try? decoder.decode(PCodePastPR.Status.self, from: Data(line.utf8)),
                              status.repo.utf8.allSatisfy({ $0 < 128 }), status.repo.lowercased() == group.repo,
                              numbers.contains(status.number) else { continue }
                        let id = PCodePastPR.CheckID(project: group.project, id: "\(group.repo)#\(status.number)")
                        checks[id] = .live(status)
                    }
                }
                await publish(trusted(group.project) ? checks : saved)
            }
        }
    }
}
