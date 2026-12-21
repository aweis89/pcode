import AppKit
import Combine
import Darwin
import Foundation
import GhosttyKit
import SwiftUI

/// Settled events and latest active-branch plan parsed from a session's `transcript.jsonl`,
/// together with a pre-reduced `PCodePreparedHistory` built off the main thread.
struct PCodeSettledJournal: Equatable {
    let id: UUID
    let events: [PCodeHostEvent]
    let plan: [PCodePlanItem]
    let end: Int
    let prepared: PCodePreparedHistory?
    /// Complete-line file stat of `transcript.jsonl` (`end == size`), or nil when read from
    /// memory, modified mid-read, or ending in a torn partial line.
    let stamp: PCodeJournalStamp?
    /// Active `/tree` node id (`""` when no node is active).
    let activeNode: String

    init(
        id: UUID = UUID(),
        events: [PCodeHostEvent],
        plan: [PCodePlanItem],
        end: Int,
        prepared: PCodePreparedHistory? = nil,
        stamp: PCodeJournalStamp? = nil,
        activeNode: String = ""
    ) {
        self.id = id
        self.events = events
        self.plan = plan
        self.end = end
        self.prepared = prepared
        self.stamp = stamp
        self.activeNode = activeNode
    }

    static func == (lhs: PCodeSettledJournal, rhs: PCodeSettledJournal) -> Bool {
        lhs.end == rhs.end && lhs.plan == rhs.plan && lhs.events == rhs.events
    }

    static let empty = PCodeSettledJournal(events: [], plan: [], end: 0)
}

/// Which version of a session's `transcript.jsonl` is on disk: it changes whenever the file does.
struct PCodeJournalStamp: Equatable {
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: Int64
    let inode: UInt64

    init(mtimeSec: Int, mtimeNsec: Int, size: Int64, inode: UInt64) {
        self.mtimeSec = mtimeSec
        self.mtimeNsec = mtimeNsec
        self.size = size
        self.inode = inode
    }

    init(stat st: stat) {
        mtimeSec = Int(st.st_mtimespec.tv_sec)
        mtimeNsec = Int(st.st_mtimespec.tv_nsec)
        size = Int64(st.st_size)
        inode = st.st_ino
    }

    /// The regular file at `path`, owned by this user.
    init?(path: String) {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid()
        else { return nil }
        self.init(stat: st)
    }

}

/// Shared mtime/size-keyed LRU cache for parsed `transcript.jsonl` files, shared between
/// sidebar Peek and `PCodeLiveTranscriptController.preloadJournal` so waking a peeked
/// session into a live pane renders synchronously with zero blank frame.
final class PCodeJournalCache {
    static let shared = PCodeJournalCache()

    private typealias Stamp = PCodeJournalStamp

    private struct Entry {
        let stamp: Stamp
        let journal: PCodeSettledJournal
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var inFlight: [String: [(Result<PCodeSettledJournal, Error>) -> Void]] = [:]
    private var totalBytes: Int64 = 0
    private static let maxEntries = 32
    /// Transcript bytes the cache may hold (its parsed events cost about as much again).
    /// Counting entries alone let a few long sessions with big tool outputs pin ~85 MB.
    private let maxBytes: Int64
    /// Bounded worker queue so sweeping the sidebar across many large transcripts doesn't
    /// fan out unlimited concurrent parses that contend with the main thread.
    private let workQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "pcode.journal-cache"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    init(maxBytes: Int64 = 48 * 1024 * 1024) {
        self.maxBytes = maxBytes
    }

    /// Return the cached journal if `path`'s parent dir is safe and file stat matches; nil on miss.
    func cachedIfFresh(sessionID: String, path: String) -> PCodeSettledJournal? {
        let dir = (path as NSString).deletingLastPathComponent
        guard PCodeLiveTranscriptController.isSafeOwnedDirectory(dir),
              let stamp = statStamp(path) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[sessionID], entry.stamp == stamp else { return nil }
        order.removeAll { $0 == sessionID }
        order.append(sessionID)
        return entry.journal
    }

    /// Synchronously return cached or freshly parsed settled journal (call off main thread).
    func loadSync(sessionID: String, path: String) -> PCodeSettledJournal {
        if let cached = cachedIfFresh(sessionID: sessionID, path: path) {
            return cached
        }
        let preStat = statStamp(path)
        let initial = PCodeLiveTranscriptController.readSettledInitialJournal(atPath: path)
        let prepared = initial.events.isEmpty
            ? nil
            : PCodeTranscriptEventReducer.prepareHistory(initial.events)
        let journal = PCodeSettledJournal(
            events: initial.events,
            plan: initial.plan,
            end: Int(initial.offset),
            prepared: prepared,
            stamp: initial.stamp,
            activeNode: initial.activeNode)
        if let stamp = initial.stamp ?? preStat {
            store(sessionID: sessionID, stamp: stamp, journal: journal)
        }
        return journal
    }

    /// Asynchronously load from a specific journal path on the bounded cache queue (delivers on main),
    /// deduplicating against any in-flight `load(sessionID:)` or `loadAsync` for the same path.
    func loadAsync(sessionID: String, path: String, completion: @escaping (PCodeSettledJournal) -> Void) {
        if let cached = cachedIfFresh(sessionID: sessionID, path: path) {
            DispatchQueue.main.async { completion(cached) }
            return
        }
        let key = "\(sessionID)|\(path)"
        let adapter: (Result<PCodeSettledJournal, Error>) -> Void = { result in
            if case .success(let journal) = result {
                completion(journal)
            } else {
                completion(.empty)
            }
        }
        lock.lock()
        if inFlight[key] != nil {
            inFlight[key]?.append(adapter)
            lock.unlock()
            return
        }
        inFlight[key] = [adapter]
        lock.unlock()

        workQueue.addOperation { [weak self] in
            guard let self else { return }
            let journal = self.loadSync(sessionID: sessionID, path: path)
            self.lock.lock()
            let completions = self.inFlight.removeValue(forKey: key) ?? []
            self.lock.unlock()
            DispatchQueue.main.async {
                for callback in completions {
                    callback(.success(journal))
                }
            }
        }
    }

    /// Asynchronous load for Peek (delivers on main).
    func load(sessionID: String, completion: @escaping (Result<PCodeSettledJournal, Error>) -> Void) {
        enum LoadError: LocalizedError {
            case invalidSessionID
            case missingTranscript
            case symlinkedSession

            var errorDescription: String? {
                switch self {
                case .invalidSessionID: return "Invalid session ID."
                case .missingTranscript: return "No transcript file found for this session."
                case .symlinkedSession: return "Refusing to read a symlinked session."
                }
            }
        }
        guard PCode.valid(sessionID, length: 1...64) else {
            completion(.failure(LoadError.invalidSessionID))
            return
        }
        let dir = PCodeSessionInfo.root.appendingPathComponent(sessionID)
        let path = dir.appendingPathComponent("transcript.jsonl").path
        if let cached = cachedIfFresh(sessionID: sessionID, path: path) {
            completion(.success(cached))
            return
        }
        let key = "\(sessionID)|\(path)"
        lock.lock()
        if inFlight[key] != nil {
            inFlight[key]?.append(completion)
            lock.unlock()
            return
        }
        inFlight[key] = [completion]
        lock.unlock()

        workQueue.addOperation { [weak self] in
            guard let self else { return }
            let result: Result<PCodeSettledJournal, Error>
            var dirStat = stat()
            if Darwin.lstat(dir.path, &dirStat) != 0 ||
                (dirStat.st_mode & S_IFMT) != S_IFDIR ||
                dirStat.st_uid != Darwin.getuid() {
                result = .failure(LoadError.symlinkedSession)
            } else {
                var fileStat = stat()
                if Darwin.lstat(path, &fileStat) != 0 {
                    result = .failure(LoadError.missingTranscript)
                } else if (fileStat.st_mode & S_IFMT) != S_IFREG || fileStat.st_uid != Darwin.getuid() {
                    result = .failure(LoadError.symlinkedSession)
                } else {
                    result = .success(self.loadSync(sessionID: sessionID, path: path))
                }
            }
            self.lock.lock()
            let completions = self.inFlight.removeValue(forKey: key) ?? []
            self.lock.unlock()
            DispatchQueue.main.async {
                for callback in completions {
                    callback(result)
                }
            }
        }
    }

    private func statStamp(_ path: String) -> Stamp? {
        Stamp(path: path)
    }

    private func store(sessionID: String, stamp: Stamp, journal: PCodeSettledJournal) {
        lock.lock()
        defer { lock.unlock() }
        if let old = entries[sessionID] { totalBytes -= old.stamp.size }
        entries[sessionID] = Entry(stamp: stamp, journal: journal)
        totalBytes += stamp.size
        order.removeAll { $0 == sessionID }
        order.append(sessionID)
        // The newest entry always stays, however large: it is the one about to be shown.
        while order.count > 1, order.count > Self.maxEntries || totalBytes > maxBytes {
            let evicted = order.removeFirst()
            if let entry = entries.removeValue(forKey: evicted) { totalBytes -= entry.stamp.size }
        }
    }

    /// Under memory pressure: keep the newest quarter of the byte budget on a warning, nothing on
    /// a critical one. A transcript on screen holds its own rows, so only a later Peek or pane
    /// wake re-reads from disk.
    func trim(for level: PCodeMemoryPressure.Level) {
        lock.lock()
        defer { lock.unlock() }
        // A warning still keeps the newest entry, however large, as `store` does.
        let keepBytes: Int64 = level == .critical ? -1 : maxBytes / 4
        let keepCount = level == .critical ? 0 : 1
        while order.count > keepCount, totalBytes > keepBytes {
            let evicted = order.removeFirst()
            if let entry = entries.removeValue(forKey: evicted) { totalBytes -= entry.stamp.size }
        }
    }

    /// Session IDs held, oldest first (for tests).
    var cachedSessionIDsForTesting: [String] {
        lock.lock()
        defer { lock.unlock() }
        return order
    }
}

/// Which turns a journal's selected `/tree` branch holds: pcode's `ConversationTree`,
/// reduced to the parent links and the active node that `observer_history` filters by.
struct PCodeJournalBranches {
    private var parents: [String: String?] = [:]
    private var active: String?

    /// The currently active `/tree` node id (`""` when no node is active).
    var activeNode: String { active ?? "" }

    /// A turn of the conversation itself, not a `/btw` side question (`side_record`).
    static func isMainTurnStart(_ record: [String: Any]) -> Bool {
        guard record["kind"] as? String == "turn_started" else { return false }
        switch record["side"] {
        case nil, is NSNull: return true
        case let side as [String: Any]: return side.isEmpty
        case let side as Bool: return !side
        case let side as String: return side.isEmpty
        default: return false
        }
    }

    mutating func consume(_ record: [String: Any]) {
        switch record["kind"] as? String {
        case "turn_started":
            guard let id = record["run_id"] as? String, !id.isEmpty else { return }
            // Absent: an old, linear session. Null: a root.
            let parent: String? = record.keys.contains("parent_id") ? record["parent_id"] as? String : active
            parents[id] = parent
            if Self.isMainTurnStart(record) { active = id }
        case "compaction_checkpoint":
            guard let id = record["node_id"] as? String else { return }
            parents[id] = record["parent_id"] as? String
            active = id
        case "tree_selected":
            if let id = record["node_id"] as? String, !id.isEmpty {
                active = id
            } else if record["node_id"] == nil || record["node_id"] is NSNull {
                active = nil
            }
        default:
            break
        }
    }

    /// The selected branch's turns, or nil for a journal with no turns to choose between.
    func selectedTurns() -> Set<String>? {
        guard !parents.isEmpty else { return nil }
        var path: Set<String> = []
        var node = active
        while let id = node, path.insert(id).inserted {
            node = parents[id] ?? nil
        }
        return path
    }
}

/// The transcripts of the native panes shown most recently, kept off screen with their
/// controllers parked (`PCodeLiveTranscriptController.park()`), so switching back to one
/// reuses its rows instead of re-reducing its whole journal into a new view (over a
/// second for a large one). Out of a window a transcript runs no display link or timer.
/// A parked controller holds no host connection, except a few warm ones: sessions that were
/// working, which stay connected for a while so that flipping between them in Peek or the
/// sidebar never replays the turn in progress. Main thread only.
final class PCodeParkedTranscripts {
    static let shared = PCodeParkedTranscripts()
    /// Enough to flip between a working set of sessions; parked views already release
    /// their mounted row views and attributed string caches (`releaseCachesForParking()`).
    static let capacity = 8
    /// How many of those may be warm: each goes on applying its session's live events.
    static let warmCapacity = 4
    /// How long a warm one stays connected with nobody coming back to it.
    static let warmLifetime: TimeInterval = 5 * 60

    struct Entry {
        weak var pane: PCodeSessionPane?
        weak var controller: PCodeLiveTranscriptController?
        let scrollView: PCodeTranscriptScrollView
        let theme: PCodeTranscriptTheme?
        let typography: PCodeTypographySnapshot?
        let typographyID: ObjectIdentifier?
        var parkedAt = Date()

        var isWarm: Bool { controller?.isWarm == true }

        /// Still drawn by its controller, and not in any window: safe to show again.
        var isReusable: Bool {
            scrollView.superview == nil
                && controller?.isAttached(to: scrollView.transcriptDocumentView) == true
        }
    }

    /// Oldest first.
    private(set) var entries: [Entry] = []

    /// Park `entry`'s controller and keep its view, dropping the oldest past `capacity`.
    /// False when it can't park (`PCodeLiveTranscriptController.park()`): nothing is kept.
    @discardableResult
    func park(_ entry: Entry) -> Bool {
        guard let pane = entry.pane, entry.isReusable else { return false }
        remove(pane)
        guard entry.controller?.park() == true else { return false }
        entries.append(entry)
        while entries.count > Self.capacity {
            release(entries.removeFirst())
        }
        if entry.isWarm {
            while entries.count(where: \.isWarm) > Self.warmCapacity,
                  let oldest = entries.firstIndex(where: \.isWarm) {
                release(entries.remove(at: oldest))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.warmLifetime + 1) { [weak self] in
                self?.releaseExpiredWarm(now: Date())
            }
        }
        return true
    }

    /// Disconnect the warm transcripts nobody came back to within `warmLifetime`.
    func releaseExpiredWarm(now: Date) {
        let expired: (Entry) -> Bool = { $0.isWarm && now.timeIntervalSince($0.parkedAt) >= Self.warmLifetime }
        let dropped = entries.filter(expired)
        entries.removeAll(where: expired)
        dropped.forEach(release)
    }

    /// `pane`'s parked transcript, taken out of the cache, if it can show `sessionID` on
    /// `hostID` as it is. Otherwise (`/resume` aimed at the hidden pane, a host restarted with
    /// a new id, a journal that moved on) it is let go, so the caller starts a blank view
    /// rather than showing the old rows until `attach` notices a run-loop turn later.
    func take(for pane: PCodeSessionPane, sessionID: String?, hostID: String?) -> Entry? {
        let index = entries.firstIndex(where: { $0.pane === pane })
        let entry = index.map { entries.remove(at: $0) }
        remove(nil)
        guard let entry else { return nil }
        guard entry.isReusable, entry.controller?.canResume(sessionID: sessionID, hostID: hostID) == true else {
            release(entry)
            return nil
        }
        return entry
    }

    /// True when `paneID` currently has a reusable parked transcript view.
    func contains(paneID: UUID) -> Bool {
        entries.contains { $0.pane?.id == paneID && $0.isReusable }
    }

    /// Forget `pane`'s transcript (the pane closed; nil: none), and any that can no longer
    /// be shown (their pane gone, or their controller since attached elsewhere).
    func remove(_ pane: PCodeSessionPane?) {
        let drop: (Entry) -> Bool = { $0.pane == nil || (pane != nil && $0.pane === pane) || !$0.isReusable }
        let dropped = entries.filter(drop)
        entries.removeAll(where: drop)
        dropped.forEach(release)
    }

    private func release(_ entry: Entry) {
        if entry.isReusable { entry.controller?.detach() }
    }

    /// Under memory pressure: let go of all but the newest few on a warning, all on a critical
    /// one. None of them is on screen; showing one again just builds a fresh view.
    func trim(for level: PCodeMemoryPressure.Level) {
        let keep = level == .critical ? 0 : Self.capacity / 4
        while entries.count > keep {
            release(entries.removeFirst())
        }
    }
}
