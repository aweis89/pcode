import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// A saved session, read from pcode's `sessions/<id>/session.json`. Share one
/// immutable snapshot between the index, history, sidebar groups and lookups.
/// A value stored inline cost 328 bytes in *each* of their array/dictionary slots.
final class SessionInfo: Identifiable, Hashable, Decodable, Sendable {
    static func == (lhs: SessionInfo, rhs: SessionInfo) -> Bool {
        // Reusing an index entry is the common case. On a reload compare the same
        // fields we persist, not just the ID: status/title edits must still publish.
        lhs === rhs || (lhs.id == rhs.id && LoadCache.Summary(lhs) == LoadCache.Summary(rhs))
    }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    let id: String
    let workspace: String
    let created: String?
    let updated: String
    let name: String?
    let title: String?
    let turns: Int
    /// Last recorded model (`provider:name`), for instant pre-attach and Peek display.
    let model: String?
    /// Model this session auto-switched away from after hitting a rate limit, if any.
    let rateLimitFallbackFrom: String?
    /// Model that last answered when the provider swapped `model` for another.
    let servedModel: String?
    /// The `/effort` picked in this session, for `model`; nil follows the saved one.
    let effort: String?
    /// Model team active for this session (`{"name", "lead", "worker"}`), if any.
    let team: ModelTeamInfo?
    /// What Auto chose for this session and why; nil when the user picked the model.
    let auto: AutoPickInfo?
    /// Last settled context meter label (e.g. "42k/200k"), when recorded by pcode.
    let context: String?
    /// Last recorded session status ("new", "running", "complete", "failed", "cancelled", "interrupted").
    let status: String
    /// The main checkout, for a session in one of its worktrees; absent in old sessions.
    let project: String?
    /// The session this one was forked from (`/fork`, `--fork`), if any.
    let forkedFrom: String?
    /// Shared by the read-only sessions of one model comparison (`ModelComparison`), if any.
    let comparison: String?
    /// When the session was archived (`pcode --archive-session`); nil while it is listed.
    let archivedAt: String?
    /// Precomputed at decode time off the main thread.
    let normalizedProjectPath: String
    let worktreeName: String?
    let createdDate: Date?
    let updatedDate: Date?

    private enum CodingKeys: String, CodingKey {
        case id, workspace, created, updated, name, title, turns, model, effort, team, auto, context, status, project
        case comparison
        case rateLimitFallbackFrom = "rate_limit_fallback_from"
        case servedModel = "served_model"
        case forkedFrom = "forked_from"
        case archivedAt = "archived_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        workspace = try c.decode(String.self, forKey: .workspace)
        created = try c.decodeIfPresent(String.self, forKey: .created)
        updated = try c.decode(String.self, forKey: .updated)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        turns = try c.decode(Int.self, forKey: .turns)
        model = (try c.decodeIfPresent(String.self, forKey: .model))
            .flatMap { $0.isEmpty ? nil : $0 }
        rateLimitFallbackFrom = (try c.decodeIfPresent(String.self, forKey: .rateLimitFallbackFrom))
            .flatMap { $0.isEmpty ? nil : $0 }
        servedModel = (try c.decodeIfPresent(String.self, forKey: .servedModel))
            .flatMap { $0.isEmpty ? nil : $0 }
        effort = try? c.decodeIfPresent(String.self, forKey: .effort)
        team = try? c.decodeIfPresent(ModelTeamInfo.self, forKey: .team)
        auto = try? c.decodeIfPresent(AutoPickInfo.self, forKey: .auto)
        context = (try c.decodeIfPresent(String.self, forKey: .context))
            .flatMap { $0.isEmpty ? nil : $0 }
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        project = try c.decodeIfPresent(String.self, forKey: .project)
        forkedFrom = (try c.decodeIfPresent(String.self, forKey: .forkedFrom))
            .flatMap { $0.isEmpty ? nil : $0 }
        comparison = (try c.decodeIfPresent(String.self, forKey: .comparison))
            .flatMap { $0.isEmpty ? nil : $0 }
        archivedAt = (try c.decodeIfPresent(String.self, forKey: .archivedAt))
            .flatMap { $0.isEmpty ? nil : $0 }
        let rawProject = project.flatMap { $0.isEmpty ? nil : $0 } ?? workspace
        normalizedProjectPath = Paths.normalize(rawProject)
        let normalizedWorkspace = Paths.normalize(workspace)
        worktreeName = normalizedWorkspace != normalizedProjectPath
            ? (normalizedWorkspace as NSString).lastPathComponent
            : nil
        createdDate = created.flatMap(TimeFormat.parseISO8601)
        updatedDate = TimeFormat.parseISO8601(updated)
    }

    /// Rebuild a session from its persisted index row, derived fields included
    /// (parsing dates again for every session would cost a cold launch).
    fileprivate init(_ row: LoadCache.Summary) {
        id = row.id
        workspace = row.workspace
        created = row.created
        updated = row.updated
        name = row.name
        title = row.title
        turns = row.turns
        model = row.model
        rateLimitFallbackFrom = row.rateLimitFallbackFrom
        servedModel = row.servedModel
        effort = row.effort
        team = row.team
        auto = row.auto
        context = row.context
        status = row.status
        project = row.project
        forkedFrom = row.forkedFrom
        comparison = row.comparison
        archivedAt = row.archivedAt
        normalizedProjectPath = row.normalizedProjectPath
        worktreeName = row.worktreeName
        createdDate = row.createdReference.map(Date.init(timeIntervalSinceReferenceDate:))
        updatedDate = row.updatedReference.map(Date.init(timeIntervalSinceReferenceDate:))
    }

    /// What the sidebar groups by (main checkout for worktrees, else workspace).
    var projectPath: String { project.flatMap { $0.isEmpty ? nil : $0 } ?? workspace }

    /// Archived sessions are left out of the sidebar, recents and the board; the
    /// Archived Sessions sheet lists them.
    var isArchived: Bool { archivedAt != nil }

    /// Read the current cumulative `turns` count directly from `sessions/<id>/session.json`,
    /// returning nil if the file does not exist or cannot be parsed.
    static func diskTurnCount(sessionID: String, root: URL = SessionInfo.root) -> Int? {
        diskReadState(sessionID: sessionID, root: root)?.turns
    }

    /// Fresh turn count, archive flag and time of a last turn that failed (which isn't counted)
    /// from `session.json`, or nil when the session does not exist on disk.
    static func diskReadState(
        sessionID: String, root: URL = SessionInfo.root
    ) -> (turns: Int, archived: Bool, failed: Date?)? {
        guard PCode.valid(sessionID, length: 1...64) else { return nil }
        let file = root
            .appendingPathComponent(sessionID, isDirectory: true)
            .appendingPathComponent("session.json")
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let turns = (obj["turns"] as? NSNumber)?.intValue
        else { return nil }
        let archived = (obj["archived_at"] as? String).map { !$0.isEmpty } ?? false
        let hasFailed = ["failed", "interrupted"].contains(obj["status"] as? String)
        return (turns, archived, hasFailed ? (obj["updated"] as? String).flatMap(TimeFormat.parseISO8601) : nil)
    }

    /// Whether a pcode process holds this session now: pcode keeps an
    /// exclusive `flock` on its `.lock` while it is open (`sessions.is_open`).
    /// Reopening one of those would only continue a copy of it.
    static func isOpen(_ id: String, root: URL = root) -> Bool {
        let path = root.appendingPathComponent(id).appendingPathComponent(".lock").path
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { return errno == EWOULDBLOCK }
        flock(fd, LOCK_UN)
        return false
    }

    static let untitledLabel = "Untitled session"
    /// What an open pane is called before it has any title (`Workspace.displayTitle`).
    static let newSessionLabel = "New session"

    /// A stand-in, not a real title: it can't name the session or tell it apart.
    static func isPlaceholderTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == untitledLabel || trimmed == newSessionLabel
    }

    var label: String {
        if let name, !name.isEmpty { return name }
        if let title, !title.isEmpty { return title }
        return Self.untitledLabel
    }

    var directoryName: String { (workspace as NSString).lastPathComponent }

    struct LiveHostRecord: Equatable {
        let id: String
        let pid: Int32
        let sessionID: String
        let showThinking: String?
    }

    private struct LiveHostJSONEntry: Decodable {
        let id: String
        let pid: Int32
        let session_id: String?
        let state: String?
        let show_thinking: String?
    }

    private static func readLiveHostRecord(
        at file: URL,
        uid: uid_t,
        decoder: JSONDecoder,
        isAlive: (Int32) -> Bool
    ) -> LiveHostRecord? {
        var jsonStat = stat()
        guard Darwin.lstat(file.path, &jsonStat) == 0,
              (jsonStat.st_mode & S_IFMT) == S_IFREG,
              jsonStat.st_uid == uid,
              let data = try? Data(contentsOf: file),
              let entry = try? decoder.decode(LiveHostJSONEntry.self, from: data),
              PCode.valid(entry.id, length: 1...64),
              entry.id == file.deletingPathExtension().lastPathComponent,
              (entry.state ?? "") != "stopped",
              entry.pid > 0,
              isAlive(entry.pid)
        else { return nil }
        let thinking = (entry.show_thinking?.isEmpty == false) ? entry.show_thinking : nil
        return LiveHostRecord(
            id: entry.id,
            pid: entry.pid,
            sessionID: entry.session_id ?? "",
            showThinking: thinking)
    }

    /// Running background hosts (`hosts/<id>.json`), including brand-new ones
    /// that do not have a `session_id` yet, with their advertised `show_thinking` mode.
    static func liveHostRecords(
        in directory: URL = hostRoot,
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && HostProcess.isPCodeOrHost($0) }
    ) -> [LiveHostRecord] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        let uid = Darwin.getuid()
        let decoder = JSONDecoder()
        var entries: [LiveHostRecord] = []
        for file in files where file.pathExtension == "json" {
            if let record = readLiveHostRecord(at: file, uid: uid, decoder: decoder, isAlive: isAlive) {
                entries.append(record)
            }
        }
        return entries
    }

    /// Running background hosts (`hosts/<id>.json`), including brand-new ones
    /// that do not have a `session_id` yet.
    static func liveHostEntries(
        in directory: URL = hostRoot,
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && HostProcess.isPCodeOrHost($0) }
    ) -> [(id: String, pid: Int32, sessionID: String)] {
        liveHostRecords(in: directory, isAlive: isAlive)
            .map { (id: $0.id, pid: $0.pid, sessionID: $0.sessionID) }
    }

    /// Sessions a running background host holds (pcode's `hosts/<id>.json`
    /// entries, as `host_protocol.list_hosts` reads them).
    static func hosted() -> Set<String> {
        Set(liveHostEntries().map(\.sessionID).filter { !$0.isEmpty })
    }

    private static func validHostSocketPath(hostID: String, in directory: URL, uid: uid_t) -> String? {
        let sockURL = directory.appendingPathComponent("\(hostID).sock")
        var sockStat = stat()
        guard Darwin.lstat(sockURL.path, &sockStat) == 0,
              (sockStat.st_mode & S_IFMT) == S_IFSOCK,
              sockStat.st_uid == uid
        else { return nil }
        return sockURL.path
    }

    /// Find the live host matching `hostID` or `sessionID`, together with its socket path
    /// (when present and valid) and its advertised `show_thinking` mode (nil from older hosts).
    static func liveHostTarget(
        forSessionID sessionID: String?,
        hostID: String? = nil,
        in directory: URL = hostRoot,
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && HostProcess.isPCodeOrHost($0) }
    ) -> (hostID: String, socketPath: String?, showThinking: String?)? {
        let validHost = (hostID?.isEmpty == false) ? hostID : nil
        let validSession = (sessionID?.isEmpty == false) ? sessionID : nil
        guard validHost != nil || validSession != nil else { return nil }
        let uid = Darwin.getuid()
        // Fast path: check the named host's own JSON + socket directly without scanning every
        // other host file and probing unrelated PIDs.
        if let validHost, PCode.valid(validHost, length: 1...64) {
            let directFile = directory.appendingPathComponent("\(validHost).json")
            if let direct = readLiveHostRecord(at: directFile, uid: uid, decoder: JSONDecoder(), isAlive: isAlive),
               let sock = validHostSocketPath(hostID: direct.id, in: directory, uid: uid)
            {
                return (direct.id, sock, direct.showThinking)
            }
        }
        let entries = liveHostRecords(in: directory, isAlive: isAlive)
        // Prefer an exact host ID match, then fall back to matching by session ID
        // (e.g. after `/restart` replaces the host with a successor for the same session).
        let ordered = entries.filter { $0.id == validHost }
            + entries.filter { $0.id != validHost && validSession != nil && !$0.sessionID.isEmpty && $0.sessionID == validSession }
        var fallback: LiveHostRecord?
        for entry in ordered {
            if fallback == nil { fallback = entry }
            if let sock = validHostSocketPath(hostID: entry.id, in: directory, uid: uid) {
                return (entry.id, sock, entry.showThinking)
            }
        }
        guard let fallback else { return nil }
        return (fallback.id, nil, fallback.showThinking)
    }

    /// Return the live Unix socket path (`hosts/<host_id>.sock`) for a running hosted session, if any.
    static func hostSocketPath(
        forSessionID sessionID: String?,
        hostID: String? = nil,
        in directory: URL = hostRoot,
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && HostProcess.isPCodeOrHost($0) }
    ) -> String? {
        liveHostTarget(forSessionID: sessionID, hostID: hostID, in: directory, isAlive: isAlive)?.socketPath
    }

    /// Last meaningful lines of a host's log file (`hosts/logs/<hostID>.log`, or
    /// `hosts/<hostID>.log` from older pcode), for the startup failure card when a
    /// host crashes before opening its socket.
    static func hostLogTail(
        hostID: String?,
        in directory: URL = hostRoot,
        maxLines: Int = 4,
        maxChars: Int = 240
    ) -> String? {
        guard let hostID, PCode.valid(hostID, length: 1...64) else { return nil }
        let candidates = [
            directory.appendingPathComponent("logs/\(hostID).log").path,
            directory.appendingPathComponent("\(hostID).log").path,
        ]
        guard let fd = candidates.lazy
            .map({ Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) })
            .first(where: { $0 >= 0 })
        else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid(),
              st.st_size > 0
        else { return nil }

        let window = min(Int(st.st_size), 8192)
        let sought = Int(st.st_size) > window
        if sought {
            _ = Darwin.lseek(fd, off_t(Int(st.st_size) - window), SEEK_SET)
        }
        var data = Data(count: window)
        var total = 0
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while total < window {
                let n = Darwin.read(fd, base.advanced(by: total), window - total)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                total += n
            }
        }
        data.count = total
        // Seeking into the middle of a large log can split a line or multi-byte UTF-8 sequence.
        let slice: Data.SubSequence
        if sought, let nl = data.firstIndex(of: 0x0A) {
            slice = data[data.index(after: nl)...]
        } else {
            slice = data[...]
        }
        let text = String(decoding: slice, as: UTF8.self)
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !($0.hasPrefix("serving ") && $0.hasSuffix(".sock")) }
        guard !lines.isEmpty else { return nil }
        let joined = lines.suffix(maxLines).joined(separator: "\n")
        guard joined.count > maxChars else { return joined }
        return "…" + String(joined.suffix(maxChars - 1))
    }

    /// Of `ids`, sessions a Restart Pcode moved, those ready to reopen: held
    /// by a host, or unlocked on two checks half a second apart (not in the
    /// gap between the old pcode letting go and its host taking over).
    /// Waits up to `timeout` for the rest; one still locked then, with no
    /// host, is held by some other process and left out. Blocks: call it
    /// off the main thread.
    static func awaitRestarted(_ ids: [String], timeout: TimeInterval = 5) -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let deadline = Date().addingTimeInterval(timeout)
        var ready = Set<String>()
        var unlocked = Set<String>()
        while true {
            let hosted = hosted()
            for id in ids where !ready.contains(id) {
                if hosted.contains(id) {
                    ready.insert(id)
                } else if isOpen(id) {
                    unlocked.remove(id)
                } else if !unlocked.insert(id).inserted {
                    ready.insert(id)
                }
            }
            if ready.count == Set(ids).count || Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        // Unlocked at the last check, with no time left for a second.
        return ready.union(unlocked)
    }

    static var hostRoot: URL {
        let env = ProcessInfo.processInfo.environment
        if let dir = env["PCODE_HOST_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        }
        return stateRoot.appendingPathComponent("pcode/hosts")
    }

    private static var stateRoot: URL {
        let state = ProcessInfo.processInfo.environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        return URL(fileURLWithPath: state)
    }

    static var root: URL {
        let env = ProcessInfo.processInfo.environment
        if let dir = env["PCODE_SESSION_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        }
        return stateRoot.appendingPathComponent("pcode/sessions")
    }

    /// Saved sessions with at least one turn (or a live host, or an unfinished/failed/cancelled turn 1),
    /// newest first by `updated`: every one, for the sidebar to slice per project.
    /// Archived sessions are left out (see `loadSplit`).
    static func load(
        root: URL = root,
        hosted: Set<String> = hosted(),
        cache: LoadCache = .shared
    ) -> [SessionInfo] {
        loadSplit(root: root, hosted: hosted, cache: cache).listed
    }

    /// `load`'s sessions, plus the archived ones (any turn count), newest first, from one scan.
    static func loadSplit(
        root: URL = root,
        hosted: Set<String> = hosted(),
        cache: LoadCache = .shared
    ) -> (listed: [SessionInfo], archived: [SessionInfo]) {
        split(cache.infos(root: root), hosted: hosted)
    }

    /// Whether this session has ever started a turn or been named/titled.
    var hasActivity: Bool {
        turns > 0
            || status == "running" || status == "failed"
            || status == "interrupted" || status == "cancelled" || status == "complete"
            || (name?.isEmpty == false) || (title?.isEmpty == false)
    }

    /// Sort sessions into the sidebar's and the archive's, keeping their order.
    static func split(
        _ infos: [SessionInfo], hosted: Set<String>
    ) -> (listed: [SessionInfo], archived: [SessionInfo]) {
        var listed: [SessionInfo] = []
        var archived: [SessionInfo] = []
        for info in infos {
            if info.isArchived {
                archived.append(info)
            } else if info.hasActivity || hosted.contains(info.id) {
                listed.append(info)
            }
        }
        return (listed, archived)
    }

    /// An index of every saved session's summary, keyed by directory name and
    /// reused while its `session.json`'s mtime and size are unchanged: a reload
    /// lists and stats every session but parses only the few that changed.
    /// It is persisted (`session-index.json` in the app's caches folder), so a
    /// cold launch parses only what changed while the app was closed too.
    /// `session.json` stays the source of truth; the index is disposable.
    final class LoadCache {
        /// Bump whenever `Summary` or what it derives (paths, dates) changes.
        static let indexVersion = 10

        /// The app's instance: persisted only for the session root it was made
        /// for, so a test (or caller) loading another root never touches it.
        static let shared = LoadCache(indexURL: defaultIndexURL, persistingFor: SessionInfo.root)

        static var defaultIndexURL: URL? {
            guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
                return nil
            }
            return caches
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? "pcode", isDirectory: true)
                .appendingPathComponent("session-index.json")
        }

        /// A session's sidebar fields, decoded and derived once.
        struct Summary: Codable, Equatable {
            let id: String
            let workspace: String
            let created: String?
            let updated: String
            let name: String?
            let title: String?
            let turns: Int
            let model: String?
            let rateLimitFallbackFrom: String?
            let servedModel: String?
            let effort: String?
            let team: ModelTeamInfo?
            let auto: AutoPickInfo?
            let context: String?
            let status: String
            let project: String?
            let forkedFrom: String?
            let comparison: String?
            let archivedAt: String?
            let normalizedProjectPath: String
            let worktreeName: String?
            let createdReference: Double?
            let updatedReference: Double?

            init(_ info: SessionInfo) {
                id = info.id
                workspace = info.workspace
                created = info.created
                updated = info.updated
                name = info.name
                title = info.title
                turns = info.turns
                model = info.model
                rateLimitFallbackFrom = info.rateLimitFallbackFrom
                servedModel = info.servedModel
                effort = info.effort
                team = info.team
                auto = info.auto
                context = info.context
                status = info.status
                project = info.project
                forkedFrom = info.forkedFrom
                comparison = info.comparison
                archivedAt = info.archivedAt
                normalizedProjectPath = info.normalizedProjectPath
                worktreeName = info.worktreeName
                createdReference = info.createdDate?.timeIntervalSinceReferenceDate
                updatedReference = info.updatedDate?.timeIntervalSinceReferenceDate
            }
        }

        /// The index stores derived fields too, unlike `session.json`. Materialize
        /// that representation only during I/O, not alongside every live snapshot.
        struct IndexedInfo: Codable {
            let info: SessionInfo

            init(_ info: SessionInfo) { self.info = info }

            init(from decoder: Decoder) throws {
                info = SessionInfo(try Summary(from: decoder))
            }

            func encode(to encoder: Encoder) throws {
                try Summary(info).encode(to: encoder)
            }
        }

        /// A nil summary caches a file that didn't parse or named another id.
        struct Row: Codable {
            let dir: String
            let sec: Int
            let nsec: Int
            let size: Int64
            let summary: IndexedInfo?

            func matches(_ stat: Darwin.stat) -> Bool {
                size == Int64(stat.st_size) && sec == Int(stat.st_mtimespec.tv_sec)
                    && nsec == Int(stat.st_mtimespec.tv_nsec)
            }
        }

        private struct IndexFile: Codable {
            let version: Int
            let root: String
            let rows: [Row]
        }

        let indexURL: URL?
        private let persistRoot: String?
        private let lock = NSLock()
        private var root: String?
        private var entries: [String: Row] = [:]
        /// What the last load returned, reused while nothing changed.
        private var sorted: [SessionInfo] = []
        private var indexRead = false
        /// Whether the index file on disk matches `entries`.
        private var persisted = false
        private let writer = DispatchQueue(label: "com.pcode.session-index", qos: .utility)
        /// The newest snapshot not yet written (guarded by `pendingLock`): a
        /// burst of reloads writes once, the latest.
        private var pendingWrite: IndexFile?
        private let pendingLock = NSLock()
        private var decodeCount = 0
        /// `session.json`s parsed since this cache was made (not counting the index).
        var decodes: Int {
            lock.lock()
            defer { lock.unlock() }
            return decodeCount
        }

        /// `indexURL` persists the index for loads of `root` (defaults to
        /// `SessionInfo.root`); nil keeps it in memory only.
        init(indexURL: URL? = nil, persistingFor root: URL? = nil) {
            self.indexURL = indexURL
            persistRoot = indexURL == nil ? nil : (root ?? SessionInfo.root).standardizedFileURL.path
        }

        /// Every session under `root` that parsed, newest first by `updated`.
        /// Blocks on disk: call it off the main thread.
        func infos(root rootURL: URL) -> [SessionInfo] {
            lock.lock()
            defer { lock.unlock() }
            let rootPath = rootURL.standardizedFileURL.path
            let persisting = indexURL != nil && rootPath == persistRoot
            if root != rootPath {
                root = rootPath
                entries = [:]
                sorted = []
                indexRead = false
                persisted = false
            }
            if !indexRead {
                indexRead = true
                if persisting, let rows = readIndex(root: rootPath) {
                    entries.reserveCapacity(rows.count)
                    for row in rows { entries[row.dir] = row }
                    sorted = Self.sortedInfos(entries.values)
                    persisted = true
                }
            }

            // Most refreshes have no misses. Don't build full paths or copy all
            // the cached rows just to check their stamps.
            let files = Self.sessionFiles(rootPath)
            let misses = files.filter { entries[$0.dir]?.matches($0.stat) != true }
            decodeCount += misses.count
            if !misses.isEmpty {
                // On first launch the entire history can need decoding.
                var parsed = [SessionInfo?](repeating: nil, count: misses.count)
                let chunk = 32
                parsed.withUnsafeMutableBufferPointer { out in
                    DispatchQueue.concurrentPerform(iterations: (misses.count + chunk - 1) / chunk) { c in
                        let decoder = JSONDecoder()
                        for k in (c * chunk)..<min(misses.count, (c + 1) * chunk) {
                            let dir = misses[k].dir
                            let path = rootPath + "/" + dir + "/session.json"
                            out[k] = (try? Data(contentsOf: URL(fileURLWithPath: path)))
                                .flatMap { try? decoder.decode(SessionInfo.self, from: $0) }
                                .flatMap { $0.id == dir ? $0 : nil }
                        }
                    }
                }
                entries.reserveCapacity(files.count)
                for (k, file) in misses.enumerated() {
                    let st = file.stat
                    entries[file.dir] = Row(
                        dir: file.dir,
                        sec: Int(st.st_mtimespec.tv_sec), nsec: Int(st.st_mtimespec.tv_nsec),
                        size: Int64(st.st_size), summary: parsed[k].map(IndexedInfo.init))
                }
            }
            // Check after inserting new rows: a deletion and an addition can
            // leave the directory count unchanged between scans.
            let removed = entries.count != files.count
            if removed {
                let present = Set(files.map(\.dir))
                entries = entries.filter { present.contains($0.key) }
            }
            if removed || !misses.isEmpty {
                sorted = Self.sortedInfos(entries.values)
                persisted = false
            }
            if persisting && !persisted {
                persisted = true
                write(IndexFile(version: Self.indexVersion, root: rootPath, rows: Array(entries.values)))
            }
            return sorted
        }

        /// Wait for a pending index write (tests).
        func flush() { writer.sync {} }

        private static func sortedInfos(_ entries: Dictionary<String, Row>.Values) -> [SessionInfo] {
            entries.compactMap { $0.summary?.info }
                .sorted { $0.updated != $1.updated ? $0.updated > $1.updated : $0.id < $1.id }
        }

        /// Each real directory in `root` (not a symlink to one) holding a
        /// regular `session.json`, with that file's stat. Stats relative to the
        /// open directory: lstat on full paths was several times slower.
        private static func sessionFiles(_ root: String) -> [(dir: String, stat: Darwin.stat)] {
            guard let dirp = opendir(root) else { return [] }
            defer { closedir(dirp) }
            let fd = dirfd(dirp)
            var files: [(dir: String, stat: Darwin.stat)] = []
            while let ent = readdir(dirp) {
                let type = ent.pointee.d_type
                let name = withUnsafeBytes(of: ent.pointee.d_name) { raw in
                    String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
                }
                if name == "." || name == ".." { continue }
                var st = Darwin.stat()
                if type == DT_UNKNOWN {
                    guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
                } else if type != DT_DIR {
                    continue
                }
                guard fstatat(fd, name + "/session.json", &st, AT_SYMLINK_NOFOLLOW) == 0,
                      (st.st_mode & S_IFMT) == S_IFREG
                else { continue }
                files.append((name, st))
            }
            return files
        }

        /// The persisted rows for `root`, or nil if the file is missing,
        /// unreadable, from another version, or for another root.
        private func readIndex(root: String) -> [Row]? {
            guard let indexURL,
                  let data = try? Data(contentsOf: indexURL),
                  let file = try? JSONDecoder().decode(IndexFile.self, from: data),
                  file.version == Self.indexVersion, file.root == root
            else { return nil }
            return file.rows
        }

        private func write(_ file: IndexFile) {
            guard let indexURL else { return }
            pendingLock.lock()
            pendingWrite = file
            pendingLock.unlock()
            writer.async { [self] in
                pendingLock.lock()
                let latest = pendingWrite
                pendingWrite = nil
                pendingLock.unlock()
                guard let latest, let data = try? JSONEncoder().encode(latest) else { return }
                try? FileManager.default.createDirectory(
                    at: indexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                // `.atomic` writes a temporary file and renames it over the old one.
                try? data.write(to: indexURL, options: .atomic)
            }
        }
    }
}
