import Foundation

/// Thread-safe memo for path normalizations that touch the file system.
///
/// `NSString.standardizingPath`, `URL.resolvingSymlinksInPath()` and
/// `URL(fileURLWithPath:)` all stat the disk, and the sidebar normalizes every folder
/// and profile directory on each recompute. Symlink targets almost never change
/// within a session, so results are kept until the TTL lapses (the whole memo is
/// flushed at once) or `PCodePathMemos.invalidateAll()` runs on a coarse event
/// (profile config reload, adding a folder). Bounded: the memo flushes itself when
/// it outgrows `capacity`. Results for paths that don't exist yet are memoized too, so
/// a path normalized before its directory appears keeps its old form until a flush;
/// app code that creates a folder and then normalizes it should invalidate first.
final class PCodePathMemo<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let ttl: TimeInterval
    private let capacity: Int
    private let now: @Sendable () -> Date
    private let compute: @Sendable (String) -> Value
    private var entries: [String: Value] = [:]
    private var expiresAt: Date
    private var flushCount = 0

    init(
        ttl: TimeInterval = 60,
        capacity: Int = 16384,
        now: @escaping @Sendable () -> Date = { Date() },
        compute: @escaping @Sendable (String) -> Value
    ) {
        self.ttl = ttl
        self.capacity = max(1, capacity)
        self.now = now
        self.compute = compute
        self.expiresAt = now().addingTimeInterval(ttl)
    }

    /// Bumped every time the memo is flushed (TTL, capacity, or invalidation), so
    /// derived caches can tell their inputs may have changed.
    var generation: Int {
        lock.lock()
        defer { lock.unlock() }
        flushIfExpired()
        return flushCount
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    func callAsFunction(_ key: String) -> Value {
        lock.lock()
        flushIfExpired()
        if let cached = entries[key] {
            lock.unlock()
            return cached
        }
        let startedAt = flushCount
        lock.unlock()
        // Compute outside the lock: it does file-system work and may re-enter other memos.
        let value = compute(key)
        lock.lock()
        // A flush mid-compute means `value` may predate an invalidation; return it, don't keep it.
        if flushCount == startedAt {
            if entries.count >= capacity { flush() }
            entries[key] = value
        }
        lock.unlock()
        return value
    }

    func invalidate() {
        lock.lock()
        flush()
        lock.unlock()
    }

    private func flushIfExpired() {
        if now() >= expiresAt { flush() }
    }

    private func flush() {
        entries.removeAll(keepingCapacity: true)
        expiresAt = now().addingTimeInterval(ttl)
        flushCount += 1
    }
}

/// The app's shared path memos.
enum PCodePathMemos {
    /// `PCodeWorkspace.normalizePath`.
    static let workspacePaths = PCodePathMemo<String> { PCodeWorkspace.uncachedNormalizePath($0) }
    /// `PCodeProfilesConfig.normalizedPath`.
    static let profilePaths = PCodePathMemo<String> { PCodeProfilesConfig.uncachedNormalizedPath($0) }
    /// `PCodeProfilesConfig` path components of an already-normalized path.
    static let profileComponents = PCodePathMemo<[String]> { PCodeProfilesConfig.uncachedPathComponents($0) }

    /// Drop every memoized path, e.g. after config reloads or a folder is added.
    static func invalidateAll() {
        workspacePaths.invalidate()
        profilePaths.invalidate()
        profileComponents.invalidate()
    }
}
