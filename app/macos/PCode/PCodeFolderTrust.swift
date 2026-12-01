import CoreFoundation
import Darwin
import Foundation

/// The directory a folder trust decision is keyed on (mirrors `pcode.trust.TrustScope`).
struct PCodeFolderTrustScope: Equatable, Hashable, Sendable {
    let path: String
    let isGitRepo: Bool
    let persistable: Bool
}

/// Resolved folder trust state for a workspace (mirrors `pcode.trust.TrustStatus`).
struct PCodeFolderTrustStatus: Equatable, Sendable {
    let scope: PCodeFolderTrustScope
    let decision: Bool?
    let matchedPath: String?
    let sessionOnly: Bool
    let trusted: Bool
    let enforced: Bool
}

/// Shared folder trust evaluator matching `src/pcode/trust.py`.
///
/// Reads `preferences.json` (`folder_trust`) and `trust.json` from pcode's user config
/// directory (`$PCODE_CONFIG_DIR`, else `$XDG_CONFIG_HOME/pcode`, else `~/.config/pcode`).
/// Inside a Git repository, keys on the main repository root (requiring bidirectional
/// worktree registration so an untrusted repo cannot spoof a `.git` file pointing at a
/// trusted repo). Outside a Git repository, walks parents up to (and stopping before)
/// `$HOME` and `/`, which are never persisted and only hold in-memory session grants.
final class PCodeFolderTrust: @unchecked Sendable {
    static let shared = PCodeFolderTrust()
    static let didChangeNotification = Notification.Name("PCodeFolderTrustDidChange")

    private static let gitLocationEnvOrder: [String] = [
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_COMMON_DIR",
        "GIT_CEILING_DIRECTORIES",
    ]
    private static let gitLocationEnvKeys: Set<String> = Set(gitLocationEnvOrder)
    private static let maxFileBytes = 16 * 1024 * 1024
    private static let maxGitPointerBytes = 64 * 1024
    private static let maxScopeCache = 256
    private static let gitTimeout: TimeInterval = 2

    private struct FileStatKey: Equatable {
        let path: String
        let dev: dev_t
        let ino: ino_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: off_t
        let uid: uid_t
        let mode: mode_t

        init(path: String, info: Darwin.stat) {
            self.path = path
            self.dev = info.st_dev
            self.ino = info.st_ino
            self.mtimeSec = info.st_mtimespec.tv_sec
            self.mtimeNsec = info.st_mtimespec.tv_nsec
            self.size = info.st_size
            self.uid = info.st_uid
            self.mode = info.st_mode
        }
    }

    private struct StoreCacheEntry {
        let fileStat: FileStatKey
        let homeDirectory: String
        let decisions: [String: Bool]
    }

    private struct PrefCacheEntry {
        let fileStat: FileStatKey
        let enforced: Bool
    }

    private struct ScopeCacheKey: Hashable {
        let resolvedPath: String
        let homeDirectory: String
        let gitEnv: [String?]
    }

    private let configDirectoryOverride: URL?
    private let environmentProvider: @Sendable () -> [String: String]
    private let homeDirectoryProvider: @Sendable () -> String
    private let enforcementOverride: Bool?
    let notificationCenter: NotificationCenter

    private let lock = NSLock()
    private var sessionDecisions: [String: Bool] = [:]
    private var storeCache: StoreCacheEntry?
    private var prefCache: PrefCacheEntry?
    private var scopeCache: [ScopeCacheKey: PCodeFolderTrustScope] = [:]

    init(
        configDirectory: URL? = nil,
        environment: (@Sendable () -> [String: String])? = nil,
        homeDirectory: (@Sendable () -> String)? = nil,
        enforcementOverride: Bool? = nil,
        notificationCenter: NotificationCenter = .default
    ) {
        self.configDirectoryOverride = configDirectory
        self.environmentProvider = environment ?? { ProcessInfo.processInfo.environment }
        self.homeDirectoryProvider = homeDirectory ?? { NSHomeDirectory() }
        self.enforcementOverride = enforcementOverride
        self.notificationCenter = notificationCenter
    }

    /// Evaluator with `folder_trust = "off"` isolated from user config, for unit tests
    /// exercising LSP behavior unrelated to folder trust.
    static func alwaysTrustedForTesting(
        notificationCenter: NotificationCenter = NotificationCenter()
    ) -> PCodeFolderTrust {
        PCodeFolderTrust(
            configDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("pcode-trust-disabled-\(UUID().uuidString)", isDirectory: true),
            enforcementOverride: false,
            notificationCenter: notificationCenter
        )
    }

    // MARK: - Config Paths

    /// User config directory: `$PCODE_CONFIG_DIR`, else `$XDG_CONFIG_HOME/pcode`, else `~/.config/pcode`.
    var configDirectoryURL: URL {
        if let override = configDirectoryOverride {
            return override
        }
        let env = environmentProvider()
        if let raw = env["PCODE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return URL(fileURLWithPath: expandTilde(raw), isDirectory: true)
        }
        if let xdg = env["XDG_CONFIG_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !xdg.isEmpty {
            return URL(fileURLWithPath: expandTilde(xdg), isDirectory: true)
                .appendingPathComponent("pcode", isDirectory: true)
        }
        return URL(fileURLWithPath: homeDirectoryProvider(), isDirectory: true)
            .appendingPathComponent(".config/pcode", isDirectory: true)
    }

    var preferencesURL: URL {
        configDirectoryURL.appendingPathComponent("preferences.json")
    }

    var trustURL: URL {
        configDirectoryURL.appendingPathComponent("trust.json")
    }

    // MARK: - Public API

    func clearSessionTrust() {
        lock.lock()
        sessionDecisions.removeAll()
        storeCache = nil
        prefCache = nil
        scopeCache.removeAll()
        lock.unlock()
    }

    /// True for `$HOME` and `/`, which are never persisted to `trust.json` or inherited.
    func isNonPersistable(_ path: String) -> Bool {
        let resolved = resolvePath(path)
        let home = resolvePath(homeDirectoryProvider())
        return resolved == "/" || resolved == home
    }

    /// Whether undecided folders default to untrusted (`folder_trust = "on"`).
    /// Returns `false` only when `preferences.json` sets `"folder_trust": "off"`.
    func isFolderTrustEnforced() -> Bool {
        if let enforcementOverride {
            return enforcementOverride
        }
        let path = preferencesURL.path
        var st = Darwin.stat()
        guard stat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid()
        else {
            lock.lock()
            prefCache = nil
            lock.unlock()
            return true
        }
        let statKey = FileStatKey(path: path, info: st)
        lock.lock()
        if let cached = prefCache, cached.fileStat == statKey {
            let enforced = cached.enforced
            lock.unlock()
            return enforced
        }
        lock.unlock()

        guard let (data, readStat) = readOwnedRegularFileWithStat(atPath: path, followSymlinks: true) else {
            lock.lock()
            prefCache = nil
            lock.unlock()
            return true
        }
        let enforced: Bool
        if let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let value = raw["folder_trust"] as? String {
            enforced = (value != "off")
        } else {
            enforced = true
        }
        let entry = PrefCacheEntry(fileStat: FileStatKey(path: path, info: readStat), enforced: enforced)
        lock.lock()
        prefCache = entry
        lock.unlock()
        return enforced
    }

    /// Resolves the trust scope for `path`: main repo root inside a Git repo, else the folder itself.
    func resolveScope(for path: String) -> PCodeFolderTrustScope {
        let resolved = resolvePath(path)
        let env = environmentProvider()
        let home = resolvePath(homeDirectoryProvider())
        let cacheKey = ScopeCacheKey(
            resolvedPath: resolved,
            homeDirectory: home,
            gitEnv: Self.gitLocationEnvOrder.map { env[$0] }
        )
        lock.lock()
        if let cached = scopeCache[cacheKey] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let mainRoot: String?
        switch readGitMainRoot(resolved) {
        case .found(let found):
            mainRoot = found
        case .notGit:
            mainRoot = nil
        case .askGit:
            mainRoot = gitMainRoot(resolved)
        }
        let scope: PCodeFolderTrustScope
        if let mainRoot {
            let scopePath = resolvePath(mainRoot)
            scope = PCodeFolderTrustScope(
                path: scopePath,
                isGitRepo: true,
                persistable: scopePath != "/" && scopePath != home
            )
        } else {
            scope = PCodeFolderTrustScope(
                path: resolved,
                isGitRepo: false,
                persistable: resolved != "/" && resolved != home
            )
        }
        lock.lock()
        if scopeCache.count >= Self.maxScopeCache {
            scopeCache.removeAll()
        }
        scopeCache[cacheKey] = scope
        lock.unlock()
        return scope
    }

    /// Loads persisted folder decisions from `trust.json`, enforcing `O_NOFOLLOW` and
    /// `st_uid == getuid()`, and ignoring non-persistable (`$HOME`, `/`) or non-boolean entries.
    func loadTrustStore() -> [String: Bool] {
        let path = trustURL.path
        var st = Darwin.stat()
        guard lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid()
        else {
            lock.lock()
            storeCache = nil
            lock.unlock()
            return [:]
        }
        let home = resolvePath(homeDirectoryProvider())
        let statKey = FileStatKey(path: path, info: st)
        lock.lock()
        if let cached = storeCache, cached.fileStat == statKey, cached.homeDirectory == home {
            let decisions = cached.decisions
            lock.unlock()
            return decisions
        }
        lock.unlock()

        guard let (data, readStat) = readOwnedRegularFileWithStat(atPath: path, followSymlinks: false),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            lock.lock()
            storeCache = nil
            lock.unlock()
            return [:]
        }
        var decisions: [String: Bool] = [:]
        for (entry, value) in raw {
            guard !entry.isEmpty, let boolValue = Self.jsonBool(value) else { continue }
            let resolved = resolvePath(entry)
            if resolved == "/" || resolved == home { continue }
            decisions[resolved] = boolValue
        }
        let cacheEntry = StoreCacheEntry(
            fileStat: FileStatKey(path: path, info: readStat),
            homeDirectory: home,
            decisions: decisions
        )
        lock.lock()
        storeCache = cacheEntry
        lock.unlock()
        return decisions
    }

    /// Resolves the current trust status for `workspace`.
    func trustStatus(for workspace: String) -> PCodeFolderTrustStatus {
        let scope = resolveScope(for: workspace)
        let enforced = isFolderTrustEnforced()

        if !scope.persistable {
            lock.lock()
            let decision = sessionDecisions[scope.path]
            lock.unlock()
            let trusted = decision ?? !enforced
            return PCodeFolderTrustStatus(
                scope: scope,
                decision: decision,
                matchedPath: decision != nil ? scope.path : nil,
                sessionOnly: decision != nil,
                trusted: trusted,
                enforced: enforced
            )
        }

        let store = loadTrustStore()
        var decision: Bool?
        var matched: String?

        if scope.isGitRepo {
            if let value = store[scope.path] {
                decision = value
                matched = scope.path
            }
        } else {
            var candidate = scope.path
            while true {
                if isNonPersistable(candidate) {
                    break
                }
                if let value = store[candidate] {
                    decision = value
                    matched = candidate
                    break
                }
                let parent = (candidate as NSString).deletingLastPathComponent
                if parent == candidate || parent.isEmpty {
                    break
                }
                candidate = parent
            }
        }

        let trusted = decision ?? !enforced
        return PCodeFolderTrustStatus(
            scope: scope,
            decision: decision,
            matchedPath: matched,
            sessionOnly: false,
            trusted: trusted,
            enforced: enforced
        )
    }

    func isTrusted(_ workspace: String) -> Bool {
        trustStatus(for: workspace).trusted
    }

    /// Records a trust decision for `workspace`'s scope and returns the updated status.
    ///
    /// Decisions for `$HOME` and `/` stay in-memory (session-only) and are never written to disk.
    /// Persistable scopes are atomically written to `trust.json` with `0o600` permissions while
    /// holding `flock` on `trust.json.lock` (matching Python's `FileLock`).
    @discardableResult
    func setTrust(for workspace: String, trusted: Bool) -> PCodeFolderTrustStatus {
        lock.lock()
        scopeCache.removeAll()
        prefCache = nil
        storeCache = nil
        lock.unlock()

        let scope = resolveScope(for: workspace)
        if !scope.persistable {
            lock.lock()
            sessionDecisions[scope.path] = trusted
            lock.unlock()
            notificationCenter.post(name: Self.didChangeNotification, object: self)
            return trustStatus(for: workspace)
        }

        lock.lock()
        sessionDecisions.removeValue(forKey: scope.path)
        lock.unlock()

        writeTrustEntry(scopePath: scope.path, trusted: trusted)
        lock.lock()
        storeCache = nil
        lock.unlock()
        notificationCenter.post(name: Self.didChangeNotification, object: self)
        return trustStatus(for: workspace)
    }

    /// Canonical path matching Python's `Path.resolve()`: calls `realpath(3)` first so
    /// `<symlink>/..` is resolved through the symlink rather than collapsed lexically, and
    /// falls back to deepest-existing-ancestor walking for non-existent trailing components.
    func resolvePath(_ raw: String) -> String {
        let expanded = expandTilde(raw)
        if let resolved = realpath(expanded, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        // Path does not exist yet: standardize and resolve the deepest existing ancestor.
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
        if let resolved = realpath(standardized, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        var tail: [String] = []
        var cursor = standardized
        while cursor != "/" && !cursor.isEmpty {
            tail.append((cursor as NSString).lastPathComponent)
            let parent = (cursor as NSString).deletingLastPathComponent
            if parent == cursor { break }
            cursor = parent
            if let resolved = realpath(cursor, nil) {
                defer { free(resolved) }
                var base = String(cString: resolved)
                for component in tail.reversed() {
                    base = (base as NSString).appendingPathComponent(component)
                }
                return base
            }
        }
        return standardized
    }

    // MARK: - Persistence

    private func writeTrustEntry(scopePath: String, trusted: Bool) {
        let target = trustURL
        let dir = target.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let lockPath = target.path + ".lock"
        let lockFD = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600))
        guard lockFD >= 0 else { return }
        defer { Darwin.close(lockFD) }
        guard acquireFlock(fd: lockFD, timeout: 5) else { return }
        defer { _ = flock(lockFD, LOCK_UN) }

        var data: [String: Bool] = [:]
        if let existing = readOwnedRegularFile(atPath: target.path, followSymlinks: false),
           let raw = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] {
            for (k, v) in raw {
                if let boolVal = Self.jsonBool(v) {
                    data[k] = boolVal
                }
            }
        }
        data[scopePath] = trusted

        guard var payload = try? JSONSerialization.data(
            withJSONObject: data,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return }
        payload.append(0x0A)

        let tempURL = dir.appendingPathComponent(".trust.\(UUID().uuidString).tmp")
        let tempFD = Darwin.open(
            tempURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard tempFD >= 0 else { return }

        var renamed = false
        defer {
            if !renamed {
                _ = Darwin.unlink(tempURL.path)
            }
        }

        // Enforce 0600 explicitly regardless of process umask.
        _ = fchmod(tempFD, mode_t(0o600))
        let wroteAll = Self.writeAll(payload, to: tempFD)
        let closedOK = Darwin.close(tempFD) == 0
        guard wroteAll, closedOK else { return }

        if Darwin.rename(tempURL.path, target.path) == 0 {
            renamed = true
        }
    }

    private func acquireFlock(fd: Int32, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return true
            }
            if errno == EINTR { continue }
            if errno != EWOULDBLOCK || Date() >= deadline {
                return false
            }
            usleep(10_000)
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    // MARK: - Git Scope Resolution (mirrors trust.py)

    private enum GitRootLookup {
        case found(String)
        case notGit
        case askGit
    }

    private func readGitMainRoot(_ resolved: String) -> GitRootLookup {
        let env = environmentProvider()
        if env.keys.contains(where: { Self.gitLocationEnvKeys.contains($0) }) {
            return .askGit
        }
        var rootStat = stat()
        guard stat(resolved, &rootStat) == 0 else { return .notGit }
        guard (rootStat.st_mode & S_IFMT) == S_IFDIR else { return .notGit }
        let device = rootStat.st_dev

        var directory = resolved
        while true {
            var dirStat = stat()
            guard stat(directory, &dirStat) == 0 else { return .askGit }
            if dirStat.st_dev != device {
                return .askGit
            }
            let headPath = (directory as NSString).appendingPathComponent("HEAD")
            let objectsPath = (directory as NSString).appendingPathComponent("objects")
            if Self.isRegularFile(headPath) && Self.isDirectory(objectsPath) {
                return .askGit
            }

            let dotGit = (directory as NSString).appendingPathComponent(".git")
            if Self.isDirectory(dotGit) {
                return .found(resolvePath(directory))
            }
            if Self.isRegularFile(dotGit) {
                let dirResolved = resolvePath(directory)
                if Self.isSymlink(dotGit) {
                    let dotGitResolved = resolvePath(dotGit)
                    if !Self.isPath(dotGitResolved, insideOrEqual: dirResolved) {
                        return .askGit
                    }
                }
                guard let rawDotGit = Self.readBoundedRegularFile(atPath: dotGit, maxBytes: Self.maxGitPointerBytes) else {
                    return .askGit
                }
                let line = String(decoding: rawDotGit, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix("gitdir:") else { return .askGit }
                let rawGitdir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawGitdir.isEmpty else { return .askGit }
                let gitdirCandidate = rawGitdir.hasPrefix("/")
                    ? rawGitdir
                    : (directory as NSString).appendingPathComponent(rawGitdir)
                let gitdir = resolvePath(gitdirCandidate)

                let commondirFile = (gitdir as NSString).appendingPathComponent("commondir")
                guard let rawCommonData = Self.readBoundedRegularFile(
                    atPath: commondirFile,
                    maxBytes: Self.maxGitPointerBytes
                ) else {
                    return .askGit
                }
                let rawCommon = String(decoding: rawCommonData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawCommon.isEmpty else { return .askGit }
                let commonCandidate = rawCommon.hasPrefix("/")
                    ? rawCommon
                    : (gitdir as NSString).appendingPathComponent(rawCommon)
                let common = resolvePath(commonCandidate)
                guard (common as NSString).lastPathComponent == ".git", Self.isDirectory(common) else {
                    return .askGit
                }

                // Require bidirectional worktree registration so an untrusted repo cannot
                // spoof a `.git` file pointing at a trusted repo.
                let gitdirParent = (gitdir as NSString).deletingLastPathComponent
                let expectedWorktrees = resolvePath((common as NSString).appendingPathComponent("worktrees"))
                guard gitdirParent == expectedWorktrees else {
                    return .askGit
                }
                let backrefFile = (gitdir as NSString).appendingPathComponent("gitdir")
                guard let rawBackrefData = Self.readBoundedRegularFile(
                    atPath: backrefFile,
                    maxBytes: Self.maxGitPointerBytes
                ) else {
                    return .askGit
                }
                let rawBackref = String(decoding: rawBackrefData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawBackref.isEmpty else { return .askGit }
                let backrefCandidate = rawBackref.hasPrefix("/")
                    ? rawBackref
                    : (gitdir as NSString).appendingPathComponent(rawBackref)
                let backref = resolvePath(backrefCandidate)
                guard backref == resolvePath(dotGit) else {
                    return .askGit
                }
                return .found(resolvePath((common as NSString).deletingLastPathComponent))
            }

            if directory == "/" { break }
            let parent = (directory as NSString).deletingLastPathComponent
            if parent == directory || parent.isEmpty { break }
            directory = parent
        }
        return .notGit
    }

    private func isRegisteredWorktree(mainRoot: String, toplevel: String) -> Bool {
        let env = environmentProvider().filter { !Self.gitLocationEnvKeys.contains($0.key) }
        guard let output = Self.runGit(
            arguments: ["-c", "core.fsmonitor=false", "-C", mainRoot, "worktree", "list", "--porcelain"],
            environment: env
        ) else {
            return false
        }
        let target = resolvePath(toplevel)
        for line in output.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("worktree ") {
                let raw = line.dropFirst("worktree ".count).trimmingCharacters(in: .whitespacesAndNewlines)
                if resolvePath(raw) == target {
                    return true
                }
            }
        }
        return false
    }

    private func gitMainRoot(_ resolved: String) -> String? {
        guard let output = Self.runGit(
            arguments: ["-c", "core.fsmonitor=false", "-C", resolved, "rev-parse", "--git-common-dir", "--show-toplevel"],
            environment: environmentProvider()
        ) else {
            return nil
        }
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard lines.count >= 2 else { return nil }

        let commonCandidate = lines[0].hasPrefix("/")
            ? lines[0]
            : (resolved as NSString).appendingPathComponent(lines[0])
        let toplevelCandidate = lines[1].hasPrefix("/")
            ? lines[1]
            : (resolved as NSString).appendingPathComponent(lines[1])
        let common = resolvePath(commonCandidate)
        let toplevel = resolvePath(toplevelCandidate)

        if (common as NSString).lastPathComponent == ".git", Self.isDirectory(common) {
            let mainRoot = resolvePath((common as NSString).deletingLastPathComponent)
            if toplevel == mainRoot || isRegisteredWorktree(mainRoot: mainRoot, toplevel: toplevel) {
                return mainRoot
            }
        }
        return toplevel
    }

    private static func runGit(arguments: [String], environment: [String: String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let collected = DataBox()
        let done = DispatchSemaphore(value: 0)
        out.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                done.signal()
            } else {
                collected.append(chunk)
            }
        }
        do {
            try process.run()
        } catch {
            out.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        if done.wait(timeout: .now() + gitTimeout) == .timedOut {
            out.fileHandleForReading.readabilityHandler = nil
            process.terminate()
            return nil
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: collected.data, as: UTF8.self)
    }

    // MARK: - Helpers

    private func expandTilde(_ raw: String) -> String {
        if raw == "~" {
            return homeDirectoryProvider()
        }
        if raw.hasPrefix("~/") {
            return (homeDirectoryProvider() as NSString).appendingPathComponent(String(raw.dropFirst(2)))
        }
        return (raw as NSString).expandingTildeInPath
    }

    private static func readBoundedRegularFile(atPath path: String, maxBytes: Int) -> Data? {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = Darwin.stat()
        guard fstat(fd, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard st.st_size >= 0 && st.st_size <= Int64(maxBytes) else { return nil }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(8192, max(1, maxBytes)))
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                if data.count + n > maxBytes { return nil }
                data.append(buffer, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return data
    }

    private func readOwnedRegularFile(atPath path: String, followSymlinks: Bool) -> Data? {
        readOwnedRegularFileWithStat(atPath: path, followSymlinks: followSymlinks)?.0
    }

    private func readOwnedRegularFileWithStat(atPath path: String, followSymlinks: Bool) -> (Data, Darwin.stat)? {
        let flags: Int32 = O_RDONLY | O_CLOEXEC | (followSymlinks ? 0 : O_NOFOLLOW)
        let fd = Darwin.open(path, flags)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = Darwin.stat()
        guard fstat(fd, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard st.st_uid == getuid() else { return nil }
        guard st.st_size >= 0 && st.st_size <= Int64(Self.maxFileBytes) else { return nil }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                if data.count + n > Self.maxFileBytes { return nil }
                data.append(buffer, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return (data, st)
    }

    /// Distinguishes genuine JSON booleans from numeric `0`/`1` in `JSONSerialization`.
    private static func jsonBool(_ value: Any) -> Bool? {
        guard let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else {
            return nil
        }
        return num.boolValue
    }

    private static func isDirectory(_ path: String) -> Bool {
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
    }

    private static func isSymlink(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func isPath(_ candidate: String, insideOrEqual directory: String) -> Bool {
        if candidate == directory { return true }
        let prefix = directory == "/" ? "/" : directory + "/"
        return candidate.hasPrefix(prefix)
    }

    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()

        func append(_ chunk: Data) {
            lock.lock()
            storage.append(chunk)
            lock.unlock()
        }

        var data: Data {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }
}
