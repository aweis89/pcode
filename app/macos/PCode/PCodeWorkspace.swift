import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// SPIKE: pcode's own window, in place of Ghostty's terminal windows, tabs and splits.
///
/// A sidebar lists the sessions open here and the recent ones pcode saved;
/// picking one shows its pane: pcode's terminal (with its docked editor,
/// popups, drawer and toasts, as in a Ghostty window) and, toggled with ⌘J,
/// a shell along the bottom in the session's directory. Sessions are not
/// tabs or windows: every one lives in this window, and switching only swaps
/// which pane is shown, so a hidden session keeps running.
///
/// On by default (see `PCodeWorkspaceMode.enabled` to turn it off). pcode runs
/// as `$PCODE_COMMAND` (default `pcode`) through the user's login shell,
/// resumed with `-c <id>` in the session's own directory.
enum PCodeWorkspaceMode {
    /// On unless turned off: `PCODE_WORKSPACE=0`, or
    /// `defaults write com.pcode.terminal PCodeWorkspace -bool false` for
    /// Ghostty's own terminal windows, tabs and splits.
    static let enabled: Bool = {
        if let env = ProcessInfo.processInfo.environment["PCODE_WORKSPACE"], !env.isEmpty {
            return env != "0"
        }
        return UserDefaults.standard.object(forKey: "PCodeWorkspace") as? Bool ?? true
    }()

    static var command: String {
        let value = ProcessInfo.processInfo.environment["PCODE_COMMAND"] ?? ""
        return value.isEmpty ? "pcode" : value
    }

    /// The user's login shell: `$SHELL`, else their account's (a Dock or
    /// Finder launch may have no `SHELL`).
    static var loginShell: String {
        if let shell = ProcessInfo.processInfo.environment["SHELL"], !shell.isEmpty { return shell }
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if !path.isEmpty { return path }
        }
        return "/bin/zsh"
    }

    /// True when `path` exists as a non-directory executable file.
    private static func isExecutableRegularFile(
        _ path: String,
        fileManager: FileManager = .default
    ) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isDir)
            && !isDir.boolValue
            && fileManager.isExecutableFile(atPath: path)
    }

    /// Single-quote `text` for `fish`, where `\` and `'` are escaped inside `'...'`.
    private static func fishQuoted(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        return "'\(escaped)'"
    }

    /// True when `directory` or any ancestor contains a `.envrc` file.
    static func hasEnvrc(in directory: String, fileManager: FileManager = .default) -> Bool {
        guard !directory.isEmpty else { return false }
        var current = URL(fileURLWithPath: directory).standardizedFileURL
        while true {
            let envrc = current.appendingPathComponent(".envrc").path
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: envrc, isDirectory: &isDir), !isDir.boolValue {
                return true
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                return false
            }
            current = parent
        }
    }

    /// Locate an executable named `name` on a colon-separated `PATH`.
    static func findExecutable(
        _ name: String,
        inPath path: String,
        fileManager: FileManager = .default
    ) -> String? {
        for dir in path.split(separator: ":") where dir.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: String(dir))
                .appendingPathComponent(name)
                .path
            if isExecutableRegularFile(candidate, fileManager: fileManager) {
                return candidate
            }
        }
        return nil
    }

    /// `pcode` with `args`, through a login shell: an app launched from the
    /// Dock gets launchd's bare PATH, where a Homebrew or `uv tool` pcode is
    /// not, so only the user's own shell setup finds it.
    ///
    /// When `useDirenv` is true, goes through `direnv exec <directory>` if
    /// `direnv` is available on the login shell's PATH: direnv's shell hook
    /// only fires at an interactive prompt, so a direct command would miss
    /// `.envrc` (or keep a stale `DIRENV_DIR`).
    static func shellCommand(
        _ args: [String],
        directory: String? = nil,
        useDirenv: Bool = false,
        shell: String = loginShell,
        command: String = command
    ) -> String {
        let isFish = URL(fileURLWithPath: shell).lastPathComponent == "fish"
        let quote: (String) -> String = isFish ? fishQuoted : PCode.shellQuoted
        let commandToken = command.hasPrefix("/") ? quote(command) : command
        let cmdParts = ([commandToken] + args.map(quote)).joined(separator: " ")
        let inner: String
        if useDirenv, let directory {
            let direnvCmd = "exec direnv exec \(quote(directory)) \(cmdParts)"
            let plainCmd = "exec \(cmdParts)"
            if isFish {
                inner = "if type -q direnv; \(direnvCmd); else; \(plainCmd); end"
            } else {
                inner = "if command -v direnv >/dev/null 2>&1; then \(direnvCmd); else \(plainCmd); fi"
            }
        } else {
            inner = "exec \(cmdParts)"
        }
        return "\(PCode.shellQuoted(shell)) -l -c \(PCode.shellQuoted(inner))"
    }

    /// Cached login-shell environment and resolved `pcode` executable so
    /// subsequent panes skip spawning `zsh -l` (~450ms per pane).
    struct CachedShellEnv {
        let commandPath: String
        let direnvPath: String?
        let env: [String: String]
    }

    private static let cacheLock = NSLock()
    private static var cachedEnv: CachedShellEnv?
    private static var cacheStarted = false

    private static let skipCachedEnvKeys: Set<String> = [
        "PWD", "OLDPWD", "SHLVL", "_", "TERM", "TERM_PROGRAM",
        "TERM_PROGRAM_VERSION", "COLORTERM", "TERM_SESSION_ID",
        "TERMINFO", "XDG_DATA_DIRS", "MANPATH", "VTE_VERSION", "LANGUAGE",
        "PCODE_DOCK", "PCODE_EDITOR_ONLY", "PCODE_NATIVE_TRANSCRIPT", "PCODE_HUSH_LOGIN",
        "PCODE_HOST_ID", "PCODE_PROFILE_ID", "PCODE_PROFILE_NAME",
        "PCODE_OPEN_URL_SOCKET", "PCODE_OPEN_SHIM_DIR", "PCODE_BROWSER_HELPER",
        "PCODE_OPEN_URL_BIN", "PCODE_OPEN_SHIM_IN_FLIGHT", "PCODE_PROJECT_PATH", "PCODE_PANE_ID",
        "CLAUDE_CONFIG_DIR", "PCODE_CODEX_CREDENTIALS_FILE", "CODEX_HOME",
        "PCODE_ANTIGRAVITY_APP_DATA_DIR",
    ]

    private static let envSentinel = "__PCODE_ENV_START__"

    private static func isSkippedEnvKey(_ key: String) -> Bool {
        skipCachedEnvKeys.contains(key)
            || key.hasPrefix("GHOSTTY_")
            || key.hasPrefix("DYLD_")
            || key.hasPrefix("__XCODE_")
    }

    /// The `-c` script that prints the sentinel, `command`'s resolved path and
    /// the login shell's environment. It is POSIX sh; fish can't parse it, so
    /// under fish it runs in `/bin/sh`, which inherits fish's exported setup.
    static func loginShellProbe(shell: String, command: String) -> String {
        let probe = "p=$(command -v \(PCode.shellQuoted(command)) 2>/dev/null) || exit 1; printf '\\0%s\\0%s\\0' \(PCode.shellQuoted(envSentinel)) \"$p\"; /usr/bin/env -0"
        guard URL(fileURLWithPath: shell).lastPathComponent == "fish" else { return probe }
        return "exec /bin/sh -c \(fishQuoted(probe))"
    }

    /// Warm the login-shell cache once in the background. Safe to call repeatedly.
    static func warmLoginShellCache() {
        cacheLock.lock()
        if cacheStarted {
            cacheLock.unlock()
            return
        }
        cacheStarted = true
        // Entered under the lock, so `awaitLoginShellCache` never sees the
        // warm-up started but the group still empty.
        cacheWarming.enter()
        cacheLock.unlock()

        let shell = loginShell
        let cmd = command
        let baseEnv = ProcessInfo.processInfo.environment.filter { !isSkippedEnvKey($0.key) }
        PCodeStartupTrace.mark("login-shell env warm start")

        DispatchQueue.global(qos: .userInitiated).async {
            defer { cacheWarming.leave() }
            let probe = loginShellProbe(shell: shell, command: cmd)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: shell)
            proc.arguments = ["-l", "-c", probe]
            proc.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
            proc.environment = baseEnv
            let out = Pipe()
            proc.standardOutput = out
            proc.standardError = FileHandle.nullDevice
            proc.standardInput = FileHandle.nullDevice

            let timeout = DispatchWorkItem {
                if proc.isRunning { proc.terminate() }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5.0, execute: timeout)
            defer { timeout.cancel() }

            do {
                try proc.run()
            } catch {
                return
            }

            let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return }

            let sentinelData = Data(envSentinel.utf8)
            let chunks = data.split(separator: 0, omittingEmptySubsequences: false)
            guard let sentinelIndex = chunks.firstIndex(where: { $0 == sentinelData }),
                  sentinelIndex + 1 < chunks.count,
                  let resolvedPath = String(data: chunks[sentinelIndex + 1], encoding: .utf8),
                  resolvedPath.hasPrefix("/"),
                  FileManager.default.isExecutableFile(atPath: resolvedPath) else { return }

            // Only record vars the login shell added or modified relative to
            // baseEnv so Ghostty's own env setup and stripped vars stay intact.
            var env: [String: String] = [:]
            for chunk in chunks[(sentinelIndex + 2)...] where !chunk.isEmpty {
                guard let entry = String(data: chunk, encoding: .utf8),
                      let eq = entry.firstIndex(of: "=") else { continue }
                let key = String(entry[..<eq])
                if isSkippedEnvKey(key) { continue }
                let value = String(entry[entry.index(after: eq)...])
                if baseEnv[key] != value {
                    env[key] = value
                }
            }

            // Preserve Ghostty's bundle binary dir on PATH since env_override
            // applies after Exec.zig appends exe_dir.
            if let path = env["PATH"],
               let exeDir = Bundle.main.executableURL?.deletingLastPathComponent().path,
               !path.split(separator: ":").contains(Substring(exeDir)) {
                env["PATH"] = "\(path):\(exeDir)"
            }

            let effectivePath = env["PATH"] ?? baseEnv["PATH"] ?? ""
            let direnvPath = findExecutable("direnv", inPath: effectivePath)

            cacheLock.lock()
            cachedEnv = CachedShellEnv(commandPath: resolvedPath, direnvPath: direnvPath, env: env)
            cacheLock.unlock()
            PCodeStartupTrace.mark("login-shell env cached")
        }
    }

    /// Settles when the warm-up started by `warmLoginShellCache` ends, ready or failed.
    private static let cacheWarming = DispatchGroup()

    /// Block (off the main thread) up to `timeout` for the login-shell cache,
    /// so panes made right after launch take the direct command rather than
    /// each paying for its own login shell. Starts the warm-up if needed.
    static func awaitLoginShellCache(timeout: TimeInterval) {
        warmLoginShellCache()
        _ = cacheWarming.wait(timeout: .now() + timeout)
    }

    /// Resolved absolute path to `pcode` once the login-shell cache has warmed, if any.
    static var cachedCommandPath: String? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedEnv?.commandPath
    }

    /// Direct command + cached login-shell env once ready, else the login-shell fallback.
    static func launchConfig(
        _ args: [String],
        directory: String
    ) -> (command: String, env: [String: String]) {
        warmLoginShellCache()
        cacheLock.lock()
        let cached = cachedEnv
        cacheLock.unlock()
        return buildLaunchConfig(
            args,
            directory: directory,
            cached: cached,
            baseEnvironment: ProcessInfo.processInfo.environment
        )
    }

    static func buildLaunchConfig(
        _ args: [String],
        directory: String,
        cached: CachedShellEnv?,
        baseEnvironment: [String: String],
        shell: String = loginShell,
        command: String = command,
        fileManager: FileManager = .default
    ) -> (command: String, env: [String: String]) {
        guard let cached,
              isExecutableRegularFile(cached.commandPath, fileManager: fileManager) else {
            let hasDirenvDir = !(baseEnvironment["DIRENV_DIR"] ?? "").isEmpty
            let shouldUseDirenv = hasDirenvDir || hasEnvrc(in: directory, fileManager: fileManager)
            return (
                shellCommand(
                    args,
                    directory: directory,
                    useDirenv: shouldUseDirenv,
                    shell: shell,
                    command: command
                ),
                [:]
            )
        }
        let hasDirenvDir = !(cached.env["DIRENV_DIR"] ?? baseEnvironment["DIRENV_DIR"] ?? "").isEmpty
        let shouldUseDirenv = hasDirenvDir || hasEnvrc(in: directory, fileManager: fileManager)
        // Pass through `env --` so `exec -l` doesn't prepend `-` to argv[0] of
        // a venv-backed Python entry point, and paths with `=` aren't parsed as
        // variable assignments.
        var parts = ["/usr/bin/env", "--"]
        if shouldUseDirenv,
           let direnvPath = cached.direnvPath,
           isExecutableRegularFile(direnvPath, fileManager: fileManager) {
            parts += [PCode.shellQuoted(direnvPath), "exec", PCode.shellQuoted(directory)]
        }
        parts += [PCode.shellQuoted(cached.commandPath)] + args.map(PCode.shellQuoted)
        return (parts.joined(separator: " "), cached.env)
    }
}

/// A saved session, read from pcode's `sessions/<id>/session.json`.
struct PCodeSessionInfo: Identifiable, Hashable, Decodable {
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
    /// Model team active for this session (`{"name", "lead", "worker"}`), if any.
    let team: PCodeModelTeamInfo?
    /// Last settled context meter label (e.g. "42k/200k"), when recorded by pcode.
    let context: String?
    /// Last recorded session status ("new", "running", "complete", "failed", "cancelled", "interrupted").
    let status: String
    /// The main checkout, for a session in one of its worktrees; absent in old sessions.
    let project: String?
    /// The session this one was forked from (`/fork`, `--fork`), if any.
    let forkedFrom: String?
    /// When the session was archived (`pcode --archive-session`); nil while it is listed.
    let archivedAt: String?
    /// Precomputed at decode time off the main thread.
    let normalizedProjectPath: String
    let worktreeName: String?
    let createdDate: Date?
    let updatedDate: Date?

    private enum CodingKeys: String, CodingKey {
        case id, workspace, created, updated, name, title, turns, model, team, context, status, project
        case rateLimitFallbackFrom = "rate_limit_fallback_from"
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
        team = try? c.decodeIfPresent(PCodeModelTeamInfo.self, forKey: .team)
        context = (try c.decodeIfPresent(String.self, forKey: .context))
            .flatMap { $0.isEmpty ? nil : $0 }
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        project = try c.decodeIfPresent(String.self, forKey: .project)
        forkedFrom = (try c.decodeIfPresent(String.self, forKey: .forkedFrom))
            .flatMap { $0.isEmpty ? nil : $0 }
        archivedAt = (try c.decodeIfPresent(String.self, forKey: .archivedAt))
            .flatMap { $0.isEmpty ? nil : $0 }
        let rawProject = project.flatMap { $0.isEmpty ? nil : $0 } ?? workspace
        normalizedProjectPath = PCodeWorkspace.normalizePath(rawProject)
        let normalizedWorkspace = PCodeWorkspace.normalizePath(workspace)
        worktreeName = normalizedWorkspace != normalizedProjectPath
            ? (normalizedWorkspace as NSString).lastPathComponent
            : nil
        createdDate = created.flatMap(PCodeWorkspace.parseISO8601)
        updatedDate = PCodeWorkspace.parseISO8601(updated)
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
        team = row.team
        context = row.context
        status = row.status
        project = row.project
        forkedFrom = row.forkedFrom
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
    static func diskTurnCount(sessionID: String, root: URL = PCodeSessionInfo.root) -> Int? {
        guard PCode.valid(sessionID, length: 1...64) else { return nil }
        let file = root
            .appendingPathComponent(sessionID, isDirectory: true)
            .appendingPathComponent("session.json")
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let turns = (obj["turns"] as? NSNumber)?.intValue
        else { return nil }
        return turns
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

    var label: String {
        if let name, !name.isEmpty { return name }
        if let title, !title.isEmpty { return title }
        return "Untitled session"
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
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && PCodeProcess.isPCodeOrHost($0) }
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
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && PCodeProcess.isPCodeOrHost($0) }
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
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && PCodeProcess.isPCodeOrHost($0) }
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
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && PCodeProcess.isPCodeOrHost($0) }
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
    ) -> [PCodeSessionInfo] {
        loadSplit(root: root, hosted: hosted, cache: cache).listed
    }

    /// `load`'s sessions, plus the archived ones (any turn count), newest first, from one scan.
    static func loadSplit(
        root: URL = root,
        hosted: Set<String> = hosted(),
        cache: LoadCache = .shared
    ) -> (listed: [PCodeSessionInfo], archived: [PCodeSessionInfo]) {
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
        _ infos: [PCodeSessionInfo], hosted: Set<String>
    ) -> (listed: [PCodeSessionInfo], archived: [PCodeSessionInfo]) {
        var listed: [PCodeSessionInfo] = []
        var archived: [PCodeSessionInfo] = []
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
        static let indexVersion = 8

        /// The app's instance: persisted only for the session root it was made
        /// for, so a test (or caller) loading another root never touches it.
        static let shared = LoadCache(indexURL: defaultIndexURL, persistingFor: PCodeSessionInfo.root)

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
            let team: PCodeModelTeamInfo?
            let context: String?
            let status: String
            let project: String?
            let forkedFrom: String?
            let archivedAt: String?
            let normalizedProjectPath: String
            let worktreeName: String?
            let createdReference: Double?
            let updatedReference: Double?

            init(_ info: PCodeSessionInfo) {
                id = info.id
                workspace = info.workspace
                created = info.created
                updated = info.updated
                name = info.name
                title = info.title
                turns = info.turns
                model = info.model
                rateLimitFallbackFrom = info.rateLimitFallbackFrom
                team = info.team
                context = info.context
                status = info.status
                project = info.project
                forkedFrom = info.forkedFrom
                archivedAt = info.archivedAt
                normalizedProjectPath = info.normalizedProjectPath
                worktreeName = info.worktreeName
                createdReference = info.createdDate?.timeIntervalSinceReferenceDate
                updatedReference = info.updatedDate?.timeIntervalSinceReferenceDate
            }
        }

        /// One session directory: its `session.json`'s stamp and summary, or no
        /// summary when the file didn't parse or names another id (so it isn't
        /// reread until it changes).
        struct Row: Codable, Equatable {
            let dir: String
            let sec: Int
            let nsec: Int
            let size: Int64
            let summary: Summary?
        }

        private struct IndexFile: Codable {
            let version: Int
            let root: String
            let rows: [Row]
        }

        private struct Entry {
            let row: Row
            let info: PCodeSessionInfo?
        }

        let indexURL: URL?
        private let persistRoot: String?
        private let lock = NSLock()
        private var root: String?
        private var entries: [String: Entry] = [:]
        /// What the last load returned, reused while nothing changed.
        private var sorted: [PCodeSessionInfo] = []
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
        /// `PCodeSessionInfo.root`); nil keeps it in memory only.
        init(indexURL: URL? = nil, persistingFor root: URL? = nil) {
            self.indexURL = indexURL
            persistRoot = indexURL == nil ? nil : (root ?? PCodeSessionInfo.root).standardizedFileURL.path
        }

        /// Every session under `root` that parsed, newest first by `updated`.
        /// Blocks on disk: call it off the main thread.
        func infos(root rootURL: URL) -> [PCodeSessionInfo] {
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
                    for row in rows {
                        entries[row.dir] = Entry(row: row, info: row.summary.map(PCodeSessionInfo.init))
                    }
                    sorted = Self.sortedInfos(entries.values)
                    persisted = true
                }
            }

            // List and stat every session; keep entries whose stamp still matches.
            var slots: [(dir: String, path: String, stat: Darwin.stat, entry: Entry?)] = []
            slots.reserveCapacity(entries.count + 16)
            for (dir, st) in Self.sessionFiles(rootPath) {
                let path = rootPath + "/" + dir + "/session.json"
                var cached: Entry?
                if let old = entries[dir], old.row.size == Int64(st.st_size),
                   old.row.sec == Int(st.st_mtimespec.tv_sec), old.row.nsec == Int(st.st_mtimespec.tv_nsec) {
                    cached = old
                }
                slots.append((dir, path, st, cached))
            }
            // Parse the rest in parallel: with no index (first launch) that's
            // every saved session.
            let misses = slots.indices.filter { slots[$0].entry == nil }
            decodeCount += misses.count
            if !misses.isEmpty {
                var parsed = [PCodeSessionInfo?](repeating: nil, count: misses.count)
                let chunk = 32
                parsed.withUnsafeMutableBufferPointer { out in
                    DispatchQueue.concurrentPerform(iterations: (misses.count + chunk - 1) / chunk) { c in
                        let decoder = JSONDecoder()
                        for k in (c * chunk)..<min(misses.count, (c + 1) * chunk) {
                            let slot = slots[misses[k]]
                            out[k] = (try? Data(contentsOf: URL(fileURLWithPath: slot.path)))
                                .flatMap { try? decoder.decode(PCodeSessionInfo.self, from: $0) }
                                .flatMap { $0.id == slot.dir ? $0 : nil }
                        }
                    }
                }
                for (k, index) in misses.enumerated() {
                    let st = slots[index].stat
                    let row = Row(
                        dir: slots[index].dir,
                        sec: Int(st.st_mtimespec.tv_sec), nsec: Int(st.st_mtimespec.tv_nsec),
                        size: Int64(st.st_size), summary: parsed[k].map(Summary.init))
                    slots[index].entry = Entry(row: row, info: parsed[k])
                }
            }
            let changed = !misses.isEmpty || slots.count != entries.count
            if changed {
                var fresh: [String: Entry] = [:]
                fresh.reserveCapacity(slots.count)
                for slot in slots {
                    if let entry = slot.entry { fresh[slot.dir] = entry }
                }
                entries = fresh  // Drops deleted sessions.
                sorted = Self.sortedInfos(entries.values)
                persisted = false
            }
            if persisting && !persisted {
                persisted = true
                write(IndexFile(version: Self.indexVersion, root: rootPath, rows: entries.values.map(\.row)))
            }
            return sorted
        }

        /// Wait for a pending index write (tests).
        func flush() { writer.sync {} }

        private static func sortedInfos(_ entries: Dictionary<String, Entry>.Values) -> [PCodeSessionInfo] {
            entries.compactMap(\.info).sorted { $0.updated != $1.updated ? $0.updated > $1.updated : $0.id < $1.id }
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

/// One session shown in the workspace: pcode's terminal and its optional bottom shell.
final class PCodeSessionPane: ObservableObject, Identifiable {
    let id = UUID()
    /// The terminal running pcode's editor-only client, or nil in a native-composer pane.
    ///
    /// Native-composer panes (`native_composer`, step 3b) run no terminal for the session:
    /// the host is spawned headless and `composer` talks to it over its socket. Rather than
    /// keep a hidden terminal so every caller still has a surface, the surface is optional
    /// and the few things that need "the input" go through `focusInput()` and `composer`.
    /// The bottom shell split stays a Ghostty surface either way.
    let surface: Ghostty.SurfaceView?
    /// The native composer's connection to the session host, when this pane has one.
    let composer: PCodeComposerSession?
    /// The most recently mounted transcript of a native pane (a terminal pane's is on its
    /// surface, `pcodeTranscriptScrollView`), so a live peek scrolls this pane's.
    weak var transcriptScrollView: PCodeTranscriptScrollView? {
        didSet {
            guard let scrollView = transcriptScrollView else { return }
            // Set from `makeNSView` and view updates: publish after them, not inside.
            // A transcript this pane has since replaced is ignored.
            let publish: (Bool) -> Void = { [weak self, weak scrollView] shown in
                DispatchQueue.main.async {
                    guard let self, let scrollView, self.transcriptScrollView === scrollView,
                          self.showsThinking != shown else { return }
                    self.showsThinking = shown
                }
            }
            MainActor.assumeIsolated {
                let document = scrollView.transcriptDocumentView
                publish(document.showThinking)
                document.onShowThinkingChange = publish
            }
        }
    }
    /// The native transcript's thinking visibility, published for the composer's toggle.
    @Published private(set) var showsThinking = PCodeThinkingVisibility.loadDefaultFromPreferences()
    /// The transcript this pane has on screen, native or beside a terminal editor.
    var shownTranscript: PCodeTranscriptScrollView? {
        transcriptScrollView ?? surface?.pcodeTranscriptScrollView
    }
    let directory: String

    /// This pane's slice of the GUI Sandbox (`PCodeGUISandbox`); one per pane, so a
    /// relaunched pane starts with a clean allowlist.
    var guiSandboxKey: String { id.uuidString }

    /// The pane is going away: stop answering its host's browser and GUI requests, and
    /// quit (or rescue) the apps it launched on the GUI Sandbox.
    func detachAgentHandlers() {
        composer?.onBrowserAction = nil
        composer?.onGUIAction = nil
        let key = guiSandboxKey
        MainActor.assumeIsolated { PCodeGUISandbox.shared.endSession(key) }
    }

    /// The project folder this pane is grouped under (main checkout for worktrees).
    let projectPath: String
    /// Whether this pane was opened to resume an existing saved session.
    private(set) var resuming: Bool
    /// A new native session nothing has been sent from yet (`PCodeBlankPane`): it shows
    /// the empty-pane block and is listed as a draft. Once false, it stays false.
    /// Always false in a terminal pane.
    @Published private(set) var isBlank = false
    private var blankSubscription: AnyCancellable?
    /// Called when `isBlank` turns false, so the sidebar regroups the row.
    var onBlankEnded: (() -> Void)?
    /// The session pcode reports (`pcode;session;<id>`), once it has.
    @Published var sessionID: String?
    /// The session this pane was forked from (`/fork`, `--fork`), seeded immediately on
    /// fork so the sidebar nests it beneath its parent before the host finishes booting.
    @Published var forkedFrom: String?
    /// The saved label of the session this pane was opened to resume, so the
    /// sidebar names it straight away rather than as a new session until pcode
    /// boots and reports a title or the saved-session list catches up.
    var openedLabel: String?
    /// The backlog task this pane was started for, so the sidebar hides that task's row the
    /// moment the pane exists rather than when the host binds it seconds later.
    var launchedTaskID: String?
    /// `launchedTaskID` only while the start animation runs: the session row shares the
    /// backlog row's matched-geometry id just long enough to glide in. Kept longer, it would
    /// pair the transition planner's remove/insert copies on every later section move.
    var launchGlideTaskID: String?
    /// The session host pcode attaches to (`pcode;host;<id>`), even before turn 1 creates a session id.
    @Published var hostID: String?
    /// Last non-empty host id seen for this pane, kept across client teardown so closing stops the host.
    var lastHostID: String?
    /// The id the app asked pcode to start this pane's host with (`PCODE_HOST_ID`),
    /// so closing the pane stops that host even before it has reported itself.
    var launchHostID: String?
    /// Automatic host relaunch attempts already made for this pane without a successful connect.
    var hostRelaunchAttempts = 0
    /// Whether the previous automatic recovery check saw `.lock` held without a host entry
    /// (requiring two consecutive sightings avoids misclassifying a host's own startup/shutdown).
    var sawOpenElsewhere = false
    /// When this pane was last on screen (shown or peeked); hibernation counts from here.
    var lastShownAt = Date()
    /// A `release` request for hibernating this pane is in flight.
    var hibernating = false

    /// What stopping this pane's pcode would lose; nil when it can't tell.
    var work: PCodePaneWork? {
        if let composer {
            guard case .attached = composer.connection else { return nil }
            let state = composer.state
            return PCodePaneWork(
                // Starting with nothing sent loses nothing, as the strip shows.
                busy: state.busy, starting: state.startupPending && state.busy,
                draft: !(composer.textView?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                queued: state.queuedPrompts.count + composer.outbox.count, jobs: state.jobCount,
                asidesRunning: state.asidesRunning, asidesReady: state.asidesReady)
        }
        return PCodePaneWork(status: surface?.pcodeDock.composerStatus)
    }
    /// True once pcode has painted its ready UI (dock ready, or fallback timeout).
    @Published private(set) var isReady = false
    @Published private(set) var shell: Ghostty.SurfaceView?
    @Published var shellVisible = false
    /// The session's title, for the sidebar: its host's while one holds the session,
    /// else the terminal's (`PCodePaneStateResolver`). Copied out so the sidebar does
    /// not observe the whole surface, which publishes on every resize and focus change.
    @Published private(set) var title = ""
    /// Active model (`provider:name`), effort, and context usage (`used/limit`)
    /// streamed from the session host for the native window titlebar.
    @Published private(set) var modelName = ""
    @Published private(set) var rateLimitFallbackFrom = ""
    @Published private(set) var team: PCodeModelTeamInfo? = nil
    @Published private(set) var modelEffort = ""
    @Published private(set) var contextUsage = ""
    /// What the session started with (instruction files, skills, MCP servers, sandbox,
    /// branch), as its host last reported it (`session_context`).
    @Published var sessionContext = PCodeSessionContext()
    /// The session host's entry while one holds this pane's session.
    @Published private(set) var hostStatus: PCodeHostStatus?
    private var resolver = PCodePaneStateResolver()
    static let surfaceKeyPressed = Notification.Name("PCodeSessionPaneSurfaceKeyPressed")

    private var titleSubscription: AnyCancellable?
    private var metadataSubscription: AnyCancellable?
    private var hostSubscription: AnyCancellable?
    private var dockReadySubscription: AnyCancellable?
    private var inputSubscription: AnyCancellable?
    private var progressSubscription: AnyCancellable?
    private var browserPauseSubscription: AnyCancellable?
    private var inspectorOpenSubscription: AnyCancellable?
    private var lastBrowserPaused = false
    private var readyFallbackWork: DispatchWorkItem?
    private var readySafetyWork: DispatchWorkItem?

    /// What the session is doing, from its host while hosted and the native composer
    /// or terminal (OSC 9;4): waiting on user input, a turn running, a failed/incomplete
    /// state, or idle.
    enum Activity: Equatable { case idle, running, waiting, failed }
    @Published private(set) var activity: Activity = .idle
    /// Pane-level host/startup failure message (connection lost/failed or startupError).
    @Published private(set) var liveFailureReason: String?
    /// Explicit dismissal of a pane-level or unhosted failure (Clear Error / Restore Error).
    @Published var paneErrorDismissed = false
    /// Called when the pane's activity state transitions, so collapsed folder headers refresh.
    var onActivityChange: (() -> Void)?
    /// Called when a turn begins running, so the workspace clears any prior failure acknowledgment.
    var onTurnStarted: (() -> Void)?
    /// Called when a turn ends (running/waiting to idle or failed), so the workspace
    /// can mark its response unseen if nobody is looking at it.
    var onTurnFinished: (() -> Void)?
    /// A finished turn's response that hasn't been looked at here yet. Kept
    /// by session ID in the workspace, so it survives restarts.
    @Published var unseen = false
    /// Where the transcript draws its "New" divider while this pane is shown: what the
    /// user had seen of the session when they selected it with a response unread. Nil
    /// otherwise, and cleared when the pane is left.
    var newDividerPosition: PCodeNewDivider.Position?
    /// When this pane was opened; used by `reconcilePanes` for its startup grace period.
    let createdAt: Date = Date()
    /// Fallback sort key before a saved session's creation time is loaded; refreshed on `/new`.
    private(set) var sessionStartedAt: Date = Date()
    /// When the most recent turn finished in this pane during this app session.
    @Published private(set) var lastResponseDate: Date?
    /// Per-session right-hand Inspector state and live stores.
    let inspectorState: PCodeInspectorState
    let changesStore: PCodeSessionChangesStore
    let filesStore: PCodeInspectorFilesStore
    let agentsStore: PCodeInspectorAgentsStore
    let commandsStore: PCodeInspectorCommandsStore
    let treeStore: PCodeConversationTreeStore
    @Published var browserPreviewID: UUID?
    let browserStore: PCodeInspectorBrowserStore
    /// `PCODE_DEBUG_ACTIVITY_FILE`'s poller (`startDebugActivityFeed`).
    var debugActivityTimer: Timer?
    /// The history the stores above were last rebuilt from (`applyInspectorEvent`).
    var inspectorHistory = PCodeInspectorHistoryWatermark()
    /// Events deferred for `filesStore`, `agentsStore`, and `commandsStore` while the Inspector
    /// is closed (non-nil only after a `.history` arrived while closed). Each entry preserves its
    /// arrival time so live elapsed timers stay accurate if flushed mid-run. Flushed on Inspector
    /// open, item inspection, or live background-job activity.
    private var pendingDeferredInspectorEvents: [(event: PCodeHostEvent, receivedAt: Date)]?
    /// Whether `filesStore`, `agentsStore`, and `commandsStore` have a deferred history waiting.
    var hasDeferredInspectorEvents: Bool { pendingDeferredInspectorEvents != nil }
    private static let maxDeferredInspectorLiveEvents = 2_000
    /// Wired by `PCodeLiveTranscriptPane` so the conversation tree can scroll the active transcript
    /// to a turn. False when the transcript has no such turn (yet).
    var onScrollToTurn: ((String) -> Bool)?
    var navigationPosition: (() -> PCodeTranscriptPosition?)?
    var onRestoreNavigationPosition: ((PCodeTranscriptPosition) -> Bool)?
    /// Wired by `PCodeLiveTranscriptPane` so the Activity tab can reveal and highlight a tool call
    /// (auto-expanding its collapsed tool group if needed).
    var onRevealTranscriptItem: ((String) -> Bool)?
    /// Mount and history can arrive in either order. Keep the offset through both.
    private var pendingPosition: (position: PCodeTranscriptPosition, until: Date)?
    /// How long a pending reveal waits for history: past that, a later redraw (a relaunch,
    /// a reconnect) must not jump to an old search hit, nor must a turn this pane never
    /// shows (another branch).
    static let revealTurnPatience: TimeInterval = 10

    /// Scroll to `turnID` now, or once the history holding it loads (soon).
    func revealTurn(_ turnID: String) {
        restoreNavigationPosition(.turn(turnID, offset: -12))
    }

    func restoreNavigationPosition(_ position: PCodeTranscriptPosition) {
        pendingPosition = (position, Date().addingTimeInterval(Self.revealTurnPatience))
        retryPendingPosition()
    }

    func retryPendingPosition() {
        guard let pending = pendingPosition else { return }
        if pending.until <= Date() || onRestoreNavigationPosition?(pending.position) == true {
            pendingPosition = nil
        }
    }

    @MainActor
    func applyInspectorEvent(_ event: PCodeHostEvent) {
        if case .history = event, pendingPosition != nil {
            DispatchQueue.main.async { [weak self] in self?.retryPendingPosition() }
        }
        if case .sessionMetadata(let model, let effort, let context, let fallbackFrom, let team) = event {
            if modelName != model { modelName = model }
            if rateLimitFallbackFrom != fallbackFrom { rateLimitFallbackFrom = fallbackFrom }
            if self.team != team { self.team = team }
            if modelEffort != effort { modelEffort = effort }
            if contextUsage != context { contextUsage = context }
            return
        }
        if case .sessionContext(let context) = event {
            if sessionContext != context { sessionContext = context }
            return
        }
        guard inspectorHistory.shouldApply(event, sessionID: sessionID) else {
            // The tree rereads every branch from disk (off the main thread) on `.history`,
            // which can hold branches the active history doesn't show: keep doing that.
            treeStore.apply(event)
            return
        }
        changesStore.setDefersHunkParsing(!inspectorState.isOpen)
        changesStore.apply(event)
        noteSessionEditsIfAny()
        if inspectorState.isOpen {
            flushDeferredInspectorEvents()
            filesStore.apply(event)
            agentsStore.apply(event)
            commandsStore.apply(event)
        } else {
            applyOrDeferClosedInspectorEvent(event)
        }
        treeStore.apply(event)
    }

    @MainActor
    private func noteSessionEditsIfAny() {
        if inspectorState.fileListIsAutomatic, !changesStore.sessionFiles.isEmpty {
            inspectorState.sessionEditsBegan(hasOpenFile: filesStore.activeBuffer != nil)
        }
    }

    /// Apply a burst of host events (a connect's catch-up) with each Inspector store
    /// rebuilding its lists once at the end; per event, each rebuild re-sorted everything
    /// and a long busy turn held the main thread for seconds.
    @MainActor
    func coalescingInspectorRebuilds(_ body: () -> Void) {
        changesStore.coalescingRebuilds {
            agentsStore.coalescingRebuilds {
                commandsStore.coalescingRebuilds(body)
            }
        }
        // `sessionFiles` was stale during the batch.
        noteSessionEditsIfAny()
    }

    @MainActor
    func flushDeferredInspectorEvents() {
        if inspectorState.isOpen {
            changesStore.setDefersHunkParsing(false)
        }
        guard let queued = pendingDeferredInspectorEvents else { return }
        pendingDeferredInspectorEvents = nil
        for item in queued {
            filesStore.apply(item.event)
            agentsStore.apply(item.event, now: item.receivedAt)
            commandsStore.apply(item.event, now: item.receivedAt)
        }
    }

    @MainActor
    func invalidateDeferredInspectorReplay() {
        inspectorHistory.invalidate()
        pendingDeferredInspectorEvents = nil
    }

    @MainActor
    private func applyOrDeferClosedInspectorEvent(_ event: PCodeHostEvent) {
        let now = Date()
        switch event {
        case .history:
            // Applying `.history` resets `commandsStore`, including any post-turn failed job pill.
            commandsStore.clearPostTurnFailedJobs()
            // Replace any older buffered history + live tail; the Inspector only needs the latest.
            pendingDeferredInspectorEvents = [(event, now)]
        case .conversationReset:
            pendingDeferredInspectorEvents = nil
            filesStore.apply(event)
            agentsStore.apply(event, now: now)
            commandsStore.apply(event, now: now)
        default:
            guard pendingDeferredInspectorEvents != nil else {
                filesStore.apply(event)
                agentsStore.apply(event, now: now)
                commandsStore.apply(event, now: now)
                return
            }
            if case .turnStarted(_, let isSide, _, _, _) = event, !isSide {
                commandsStore.clearPostTurnFailedJobs()
            }
            if Self.requiresImmediateCommandsStoreUpdate(event) {
                flushDeferredInspectorEvents()
                filesStore.apply(event)
                agentsStore.apply(event, now: now)
                commandsStore.apply(event, now: now)
                return
            }
            guard Self.affectsDeferredInspectorStores(event) else { return }
            if (pendingDeferredInspectorEvents?.count ?? 0) >= Self.maxDeferredInspectorLiveEvents {
                flushDeferredInspectorEvents()
                filesStore.apply(event)
                agentsStore.apply(event, now: now)
                commandsStore.apply(event, now: now)
            } else {
                pendingDeferredInspectorEvents?.append((event, now))
            }
        }
    }

    /// Background job events drive the composer footer's running/failed job pills even while
    /// the Inspector is closed, so flush before applying them.
    private static func requiresImmediateCommandsStoreUpdate(_ event: PCodeHostEvent) -> Bool {
        switch event {
        case .toolStarted(let callID, _, let name, _, _, _, _, _, _, _, let isBackgroundJob, _, _, _):
            return isBackgroundJob || PCodeInspectorCommandsStore.looksLikeBackgroundJob(name: name, callID: callID)
        case .toolSummary(
            callID: let callID, parentCallID: let parentCallID, name: let name,
            detail: _, command: _, failed: let failed, elapsedSeconds: _, error: _,
            result: let result, isBackgroundJob: let isBackgroundJob, exitCode: _,
            isJobFinished: let isJobFinished, toolKind: _, mcpServer: _, mcpTool: _,
            outcome: _, purpose: _
        ):
            if isBackgroundJob
                || isJobFinished
                || PCodeInspectorCommandsStore.looksLikeBackgroundJob(name: name, callID: callID)
            {
                return true
            }
            return parentCallID.isEmpty
                && !failed
                && !callID.isEmpty
                && PCodeInspectorCommandsStore.runningJobID(in: result) != nil
        case .commandOutput(let callID, _, _):
            return callID.hasPrefix(PCodeInspectorCommandsStore.watchedJobPrefix)
        default:
            return false
        }
    }

    /// Whether `filesStore`, `agentsStore`, or `commandsStore` consumes `event`; streaming
    /// text/thinking deltas and UI-only events are skipped so the deferred buffer stays small.
    private static func affectsDeferredInspectorStores(_ event: PCodeHostEvent) -> Bool {
        switch event {
        case .textDelta, .thinkingDelta, .message, .thinking, .editPreview,
             .warning, .error, .thinkingMode, .sessionMetadata, .sessionContext, .sessionState:
            return false
        default:
            return true
        }
    }

    @MainActor
    func openFileInInspector(path: String, line: Int? = nil, endLine: Int? = nil) {
        filesStore.willNavigate?(.source(path, line: line, endLine: endLine))
        if let workspace = PCodeWorkspaceController.existing?.workspace,
           workspace.selectedPane === self
        {
            workspace.dismissDockedConductorIfNeeded()
        }
        flushDeferredInspectorEvents()
        filesStore.ensureTreeAndIndexLoaded()
        _ = filesStore.openFile(path: path, line: line, endLine: endLine)
        inspectorState.openSource()
    }

    /// Opens a web link clicked in this session in a new tab of its side-pane
    /// browser, when Settings › Browser › Open Links In is Pcode Browser. The tab
    /// gets the profile this session's project uses, so it shares that
    /// profile's sign-ins. Returns false (caller uses the system opener) for
    /// non-web URLs or when the setting is Default Browser.
    /// Only a workspace session pane qualifies: the Conductor shares this transcript but
    /// isn't in `panes` and shows no inspector, so selecting it would empty the window.
    /// `checkSetting: false` is for a caller that already checked it.
    @MainActor
    @discardableResult
    func openWebLink(_ url: URL, checkSetting: Bool = true) -> Bool {
        guard !checkSetting || PCodeBrowserSettingsStore.shared.opensWebLinksInPcode,
              PCodeBrowserLinkTarget.isWebLink(url),
              let workspace = PCodeWorkspaceController.existing?.workspace,
              workspace.panes.contains(where: { $0 === self })
        else { return false }
        browserStore.openUserLink(url)
        workspace.openBrowser(for: self)
        return true
    }

    convenience init(
        surface: Ghostty.SurfaceView,
        directory: String,
        projectPath: String? = nil,
        sessionID: String?,
        forkedFrom: String? = nil
    ) {
        self.init(
            surface: surface, composer: nil, directory: directory, projectPath: projectPath,
            sessionID: sessionID, forkedFrom: forkedFrom)
    }

    convenience init(
        composer: PCodeComposerSession,
        directory: String,
        projectPath: String? = nil,
        sessionID: String?,
        restoringHost: Bool = false,
        forkedFrom: String? = nil
    ) {
        self.init(
            surface: nil, composer: composer, directory: directory,
            projectPath: projectPath, sessionID: sessionID, restoringHost: restoringHost,
            forkedFrom: forkedFrom)
    }

    private init(
        surface: Ghostty.SurfaceView?,
        composer: PCodeComposerSession?,
        directory: String,
        projectPath: String?,
        sessionID: String?,
        restoringHost: Bool = false,
        forkedFrom: String? = nil
    ) {
        self.surface = surface
        self.composer = composer
        surface?.pcodeIsSessionPane = true
        self.directory = directory
        self.projectPath = PCodeWorkspace.normalizePath(projectPath ?? directory)
        self.resuming = sessionID != nil || restoringHost || forkedFrom != nil
        self.sessionID = sessionID
        self.forkedFrom = forkedFrom.flatMap { $0.isEmpty ? nil : $0 }
        let browserProject = self.projectPath
        let inspectorBundle = MainActor.assumeIsolated {
            // One sequencer between the two, so the Activity tab can order them together.
            let activitySequencer = PCodeActivitySequencer()
            return (
                PCodeInspectorState(),
                PCodeSessionChangesStore(sessionDirectory: directory),
                PCodeInspectorFilesStore(sessionDirectory: directory),
                PCodeInspectorAgentsStore(sequencer: activitySequencer),
                PCodeInspectorCommandsStore(sequencer: activitySequencer),
                PCodeConversationTreeStore(sessionID: sessionID),
                PCodeInspectorBrowserStore(projectPath: browserProject, requiresTabConsent: true)
            )
        }
        self.inspectorState = inspectorBundle.0
        if !resuming {
            // Nothing to list under Session yet: start on the workspace tree.
            MainActor.assumeIsolated { inspectorBundle.0.beginAutomaticFileList() }
        }
        self.changesStore = inspectorBundle.1
        self.filesStore = inspectorBundle.2
        self.agentsStore = inspectorBundle.3
        self.commandsStore = inspectorBundle.4
        self.treeStore = inspectorBundle.5
        self.browserStore = inspectorBundle.6
        hostSubscription = $sessionID
            .combineLatest(PCodeHostWatcher.shared.$statuses)
            .map { sessionID, statuses in sessionID.flatMap { statuses[$0] } }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                self.hostStatus = status
                if let hostID = status?.hostID { self.lastHostID = hostID }
                if self.forkedFrom == nil, let parent = status?.forkedFrom {
                    self.forkedFrom = parent
                }
                self.resolver.setHost(status)
                self.resolve()
            }
        inspectorOpenSubscription = MainActor.assumeIsolated {
            self.changesStore.setDefersHunkParsing(!self.inspectorState.isOpen)
            return self.inspectorState.$isOpen
                .removeDuplicates()
                .sink { [weak self] isOpen in
                    self?.changesStore.setDefersHunkParsing(!isOpen)
                    if isOpen {
                        self?.flushDeferredInspectorEvents()
                    }
                }
        }
        browserPauseSubscription = browserStore.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let paused = MainActor.assumeIsolated { self.browserStore.hasAnyTabPaused }
                guard paused != self.lastBrowserPaused else { return }
                self.lastBrowserPaused = paused
                self.onActivityChange?()
            }
        if let composer {
            composer.onBrowserAction = { [weak self] action, params, completion in
                Task { @MainActor in
                    guard let self else {
                        completion(["ok": false, "error": "Session closed"])
                        return
                    }
                    if action != "open" && action != "cancel_handoff",
                       self.composer?.state.browserPaneEnabled != true
                    {
                        completion(["ok": false, "error": "Side-pane browser control is off."])
                        return
                    }
                    let background = ["new_tab", "switch_tab"].contains(action) && params["background"] as? Bool == true
                    if !background && ["open", "navigate", "request_human", "screenshot", "resize_viewport", "upload", "new_tab", "switch_tab"].contains(action) {
                        self.browserPreviewID = nil
                        self.inspectorState.openBrowser()
                    }
                    let result = await self.browserStore.performRPCAction(action, params: params)
                    completion(result)
                }
            }
            composer.onGUIAction = { [weak self, weak composer] action, params, completion in
                Task { @MainActor in
                    guard let self, let composer else {
                        completion(["ok": false, "code": "no_app", "error": "Session closed"])
                        return
                    }
                    let sandbox = PCodeGUISandbox.shared.session(self.guiSandboxKey, directory: self.directory)
                    sandbox.requestActivation = { [weak composer] decide in
                        // Never replace another prompt (a tool confirm): no answer, ask again later.
                        guard let composer, composer.pendingApproval == nil else { return decide(nil) }
                        composer.pendingApproval = PCodePendingApproval(
                            title: "Let the agent use the GUI Sandbox?",
                            message: "It can launch apps on Pcode's hidden virtual display and click, type and take screenshots in the apps it launches. It can't see or touch anything else.",
                            detail: "Settings > Agents > GUI Sandbox turns this off.",
                            allowLabel: "Allow for This Session", denyLabel: "Don't Allow"
                        ) { choice in
                            switch choice {
                            case .accept: decide(true)
                            case .decline: decide(false)
                            case .cancel: decide(nil)  // Dismissed or replaced, not refused.
                            }
                        }
                    }
                    completion(await PCodeGUISandbox.shared.perform(action, params: params, session: sandbox))
                }
            }
            observeComposer(composer)
        } else if let surface {
            observeSurface(surface)
        }
    }

    /// A native pane: title and activity come from the composer's host state, connection,
    /// and approval/trust prompts; it is ready at once, since its composer takes typing
    /// from the first frame.
    private func observeComposer(_ composer: PCodeComposerSession) {
        isReady = true
        if !composer.state.model.isEmpty { modelName = composer.state.model }
        if !composer.state.rateLimitFallbackFrom.isEmpty {
            rateLimitFallbackFrom = composer.state.rateLimitFallbackFrom
        }
        if let initialTeam = composer.state.team {
            team = initialTeam
        }
        if !composer.state.effort.isEmpty { modelEffort = composer.state.effort }
        if !composer.state.context.isEmpty { contextUsage = composer.state.context }
        observeBlank(composer)
        struct ComposerMetadata: Equatable {
            let model: String
            let rateLimitFallbackFrom: String
            let team: PCodeModelTeamInfo?
            let effort: String
            let context: String
            let startupPending: Bool
        }
        metadataSubscription = composer.$state
            .map {
                ComposerMetadata(
                    model: $0.model,
                    rateLimitFallbackFrom: $0.rateLimitFallbackFrom,
                    team: $0.team,
                    effort: $0.effort,
                    context: $0.context,
                    startupPending: $0.startupPending
                )
            }
            .removeDuplicates()
            .sink { [weak self] meta in
                guard let self else { return }
                if !meta.startupPending || !meta.model.isEmpty {
                    if self.modelName != meta.model { self.modelName = meta.model }
                    if self.rateLimitFallbackFrom != meta.rateLimitFallbackFrom {
                        self.rateLimitFallbackFrom = meta.rateLimitFallbackFrom
                    }
                    if self.team != meta.team {
                        self.team = meta.team
                    }
                }
                if !meta.startupPending || !meta.effort.isEmpty {
                    if self.modelEffort != meta.effort { self.modelEffort = meta.effort }
                }
                if !meta.startupPending || !meta.context.isEmpty {
                    if self.contextUsage != meta.context { self.contextUsage = meta.context }
                }
            }
        titleSubscription = composer.$state
            .map(\.sessionTitle)
            .removeDuplicates()
            .sink { [weak self] title in
                guard let self else { return }
                self.resolver.oscTitle = title
                self.resolve()
            }
        struct ComposerSignal: Equatable {
            let activity: Activity
            let failureReason: String?
        }
        var previousActivity: Activity? = nil
        progressSubscription = composer.$state
            .combineLatest(composer.$connection, composer.$pendingApproval)
            .map { state, connection, pendingApproval -> ComposerSignal in
                if pendingApproval != nil {
                    return ComposerSignal(activity: .waiting, failureReason: nil)
                }
                if case .needsTrust = connection {
                    return ComposerSignal(activity: .waiting, failureReason: nil)
                }
                if state.hasActiveTurn {
                    return ComposerSignal(activity: .running, failureReason: nil)
                }
                if case .failed(let message) = connection {
                    let reason = message.isEmpty ? "Session host stopped" : message
                    return ComposerSignal(activity: .failed, failureReason: reason)
                }
                if !state.startupError.isEmpty {
                    return ComposerSignal(activity: .failed, failureReason: "Agent startup failed")
                }
                if state.turnOutcome == "failed" || state.turnOutcome == "interrupted" {
                    let reason = state.failedAuthProvider.isEmpty
                        ? nil
                        : PCodeAuthFailurePresentation.title(for: state.failedAuthProvider)
                    return ComposerSignal(activity: .failed, failureReason: reason)
                }
                return ComposerSignal(activity: .idle, failureReason: nil)
            }
            .removeDuplicates()
            .sink { [weak self] signal in
                guard let self else { return }
                let reasonChanged = signal.failureReason != self.liveFailureReason
                if reasonChanged {
                    self.liveFailureReason = signal.failureReason
                }
                // A new failure (or leaving `.failed`, e.g. on Reopen or a new turn) resets
                // manual dismissal, while clearing an auth-specific reason on `/model` while
                // staying `.failed` preserves the dismissal.
                if signal.activity != .failed
                    || previousActivity != .failed
                    || (reasonChanged && signal.failureReason != nil)
                {
                    self.paneErrorDismissed = false
                }
                previousActivity = signal.activity
                self.resolver.setOSCActivity(signal.activity)
                self.resolve()
            }
    }

    /// Keep `isBlank` current until it turns false for good. It starts true for a pane
    /// opened as new, so the first frame already shows it blank.
    private func observeBlank(_ composer: PCodeComposerSession) {
        var inputs = PCodeBlankPane.Inputs()
        inputs.openedAsNew = !resuming
        inputs.hasSessionID = sessionID != nil
        isBlank = PCodeBlankPane.isBlank(inputs)
        guard isBlank else { return }
        let composerInputs = composer.$hasSentInput
            .combineLatest(composer.$outbox.map { $0.filter(\.marksSent).count }, composer.$state)
        blankSubscription = composerInputs
            .combineLatest($sessionID.map { $0 != nil }, composer.transcript.$hasItems)
            .map { composerPart, hasSessionID, hasItems -> PCodeBlankPane.Inputs in
                let (sent, outboxCount, state) = composerPart
                return PCodeBlankPane.Inputs(
                    openedAsNew: true,
                    hasSessionID: hasSessionID,
                    hasSentInput: sent,
                    queuedCount: outboxCount + state.queuedPrompts.count,
                    turnRunning: state.hasActiveTurn,
                    transcriptEmpty: !hasItems)
            }
            .removeDuplicates()
            .sink { [weak self] inputs in
                guard let self, self.isBlank else { return }
                guard !PCodeBlankPane.isBlank(inputs, wasBlank: true) else { return }
                self.isBlank = false
                self.onBlankEnded?()
                // Sticky: nothing can make it blank again, so stop watching.
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isBlank else { return }
                    self.blankSubscription = nil
                }
            }
    }

    /// Restore blank empty-state tracking after an in-place `/new` conversation reset
    /// (used by Conductor so its empty-state quick actions return on fresh conversations).
    func resetToBlank() {
        guard let composer else { return }
        blankSubscription = nil
        resuming = false
        sessionID = nil
        observeBlank(composer)
    }

    /// Whether the composer holds unsent text (a pasted image is named in it).
    var hasDraft: Bool {
        !(composer?.isSubmitting ?? false) && PCodeBlankPane.hasDraft(composer?.textView?.string ?? "")
    }

    private func observeSurface(_ surface: Ghostty.SurfaceView) {
        titleSubscription = surface.$title.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] title in
                guard let self else { return }
                self.resolver.oscTitle = title
                self.resolve()
            }
        progressSubscription = surface.$progressReport
            .map { report -> Activity in
                switch report?.state {
                case .set?, .indeterminate?, .pause?: return .running
                case .error?: return .failed
                default: return .idle
                }
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] activity in
                guard let self else { return }
                self.resolver.setOSCActivity(activity)
                self.resolve()
            }
        dockReadySubscription = surface.pcodeDock.$ready
            .filter { $0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.markReady(via: "dock") }
        // pcode asks the user something before its editor starts: show it now.
        inputSubscription = surface.pcodeDock.$needsInput
            .filter { $0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.markReady(via: "input") }

        // Safety escape hatch: if pcode errors out or never enables the dock,
        // drop the boot overlay so the terminal output is always visible.
        let safety = DispatchWorkItem { [weak self] in self?.markReady(via: "safety timeout") }
        readySafetyWork = safety
        // A resumed pane shows its transcript meanwhile, and pcode reports a trust
        // prompt or held startup error itself (`startup-input`), so it waits longer
        // before giving up on a slow start and showing the bare terminal.
        let patience: TimeInterval = surface.pcodeDock.bootCovered ? 15 : 4.5
        DispatchQueue.main.asyncAfter(deadline: .now() + patience, execute: safety)
    }

    deinit {
        readyFallbackWork?.cancel()
        readySafetyWork?.cancel()
        let browser = browserStore
        Task { @MainActor in
            browser.teardown()
        }
    }

    /// Explicitly dismiss a failed/interrupted mark on this pane (Clear Error or user submit).
    func dismissFailure() {
        resolver.dismissFailure()
        resolve()
    }

    /// Undo an explicit failure dismissal on this pane (Restore Error).
    func restoreFailure() {
        resolver.restoreFailure()
        resolve()
    }

    /// Publish the title and activity the resolver settles on, and announce a started/finished turn.
    private func resolve() {
        let title = resolver.title
        if title != self.title { self.title = title }
        let activity = resolver.activity
        guard activity != self.activity else { return }
        let wasActive = self.activity == .running || self.activity == .waiting
        let started = !wasActive && (activity == .running || activity == .waiting)
        let finished = wasActive && (activity == .idle || activity == .failed)
        self.activity = activity
        if started {
            paneErrorDismissed = false
            onTurnStarted?()
        }
        if finished {
            self.lastResponseDate = Date()
            onTurnFinished?()
        }
        onActivityChange?()
    }

    /// Dismiss the startup overlay once pcode is live.
    func markReady(via reason: String = "direct") {
        guard !isReady else { return }
        PCodeStartupTrace.paneReady(via: reason)
        readyFallbackWork?.cancel()
        readyFallbackWork = nil
        readySafetyWork?.cancel()
        readySafetyWork = nil
        isReady = true
        if let surface, surface.pcodeDock.bootCovered { surface.pcodeDock.bootCovered = false }
    }

    /// Called when pcode reports its session or host ID: if `pcode;ready` hasn't
    /// arrived shortly after, dismiss the boot overlay anyway.
    func noteSessionReported() {
        // A resumed pane already shows its transcript under a compact boot card:
        // dropping that early would swap in the full-pane terminal for a moment
        // before the dock card. It waits for the dock (or the safety timeout).
        guard !isReady, readyFallbackWork == nil, let surface, !surface.pcodeDock.bootCovered else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.markReady(via: "session fallback")
        }
        readyFallbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    /// Every terminal this pane shows: pcode's editor and the optional bottom shell.
    var surfaces: [Ghostty.SurfaceView] {
        [surface, shell].compactMap { $0 }
    }

    /// The surface keys should go to: pcode's editor terminal (none in a native pane).
    var keyboardSurface: Ghostty.SurfaceView? {
        surface
    }

    /// Give the keyboard to whatever takes this pane's typing: the editor terminal or the
    /// native composer.
    func focusInput() {
        if let surface {
            Ghostty.moveFocus(to: surface)
        } else {
            composer?.focus()
        }
    }

    /// Whether `view` is (inside) one of the views that take this pane's typing.
    func ownsInput(_ view: NSView) -> Bool {
        if surfaces.contains(where: { view === $0 || view.isDescendant(of: $0) }) { return true }
        guard let text = composer?.textView else { return false }
        return view === text || view.isDescendant(of: text)
    }

    /// True when `responder` belongs to this pane's input, terminal surface, or live transcript.
    func ownsFocus(_ responder: NSResponder?) -> Bool {
        guard let view = responder as? NSView else { return false }
        if ownsInput(view) { return true }
        if let scroll = transcriptScrollView,
           view === scroll || view.isDescendant(of: scroll)
        {
            return true
        }
        return false
    }

    /// Worktree directory name when this pane runs in a worktree under `projectPath`.
    var worktreeName: String? {
        let dir = PCodeWorkspace.normalizePath(directory)
        return dir != projectPath ? (dir as NSString).lastPathComponent : nil
    }

    func clearLastResponseDate() { lastResponseDate = nil }
    func resetSessionStartedAt() { sessionStartedAt = Date() }

    /// The saved label to fall back on while the terminal has no title yet.
    func savedLabel(saved: PCodeSessionInfo?) -> String? {
        saved?.label ?? openedLabel
    }

    /// Timestamp of the last completed response for this pane (nil for brand-new 0-turn panes).
    func lastResponseDate(saved: PCodeSessionInfo?) -> Date? {
        let savedDate = (saved?.turns ?? 0) > 0 ? saved?.updatedDate : nil
        // No session yet means no assistant turn has run (e.g. a `!command` at a fresh prompt).
        let live = sessionID == nil ? nil : lastResponseDate
        switch (live, savedDate) {
        case (let live?, let disk?): return max(live, disk)
        case (let live?, nil): return live
        case (nil, let disk?): return disk
        case (nil, nil): return nil
        }
    }

    /// Sort key for ordering open panes by session creation time (falls back to `sessionStartedAt` for brand-new panes).
    static func sortDate(saved: PCodeSessionInfo?, createdAt: Date) -> Date {
        saved?.createdDate ?? createdAt
    }

    func sortDate(saved: PCodeSessionInfo?) -> Date {
        Self.sortDate(saved: saved, createdAt: sessionStartedAt)
    }

    func setShell(_ view: Ghostty.SurfaceView?) { shell = view }
}

/// A detached session currently held by a live `pcode.host` process.
struct PCodeHostedSession: Identifiable, Equatable {
    let info: PCodeSessionInfo
    let host: PCodeHostStatus

    var id: String { info.id }

    var title: String {
        PCodeWorkspace.displayTitle(paneTitle: host.title, savedLabel: info.label)
    }

    var updatedDate: Date? {
        host.updated > 0 ? Date(timeIntervalSince1970: host.updated) : info.updatedDate
    }

    var activity: PCodeSessionPane.Activity {
        if host.waitingForUser { return .waiting }
        if host.isWorking { return .running }
        if host.isFailedOutcome { return .failed }
        return .idle
    }
}

/// What a pane has going that stopping its pcode would lose, from its native
/// composer or its terminal's status strip (`pcode;composer;...`).
struct PCodePaneWork: Equatable {
    var busy = false
    var starting = false
    var draft = false
    var queued = 0
    var jobs = 0
    var asidesRunning = 0
    var asidesReady = 0

    var isQuiet: Bool {
        !busy && !starting && !draft && queued == 0 && jobs == 0 && asidesRunning == 0 && asidesReady == 0
    }

    /// From a terminal pane's status strip; nil from a pcode too old to report a draft.
    init?(status: PCodeComposerStatus?) {
        guard let status, let draft = status.draft else { return nil }
        self.init(
            busy: status.busy, starting: status.starting, draft: draft,
            queued: status.queued + status.steeringPending, jobs: status.jobs,
            asidesRunning: status.btwRunning, asidesReady: status.btwReady)
    }

    init(
        busy: Bool = false, starting: Bool = false, draft: Bool = false, queued: Int = 0,
        jobs: Int = 0, asidesRunning: Int = 0, asidesReady: Int = 0
    ) {
        self.busy = busy
        self.starting = starting
        self.draft = draft
        self.queued = queued
        self.jobs = jobs
        self.asidesRunning = asidesRunning
        self.asidesReady = asidesReady
    }
}

/// One row of a folder's open sessions: a live pane, or a dormant session that
/// is listed as open but has no process until it is selected (lazy restore,
/// hibernation). The two sort together so hibernating a pane doesn't move it.
enum PCodeOpenRow: Identifiable {
    case pane(PCodeSessionPane)
    case dormant(PCodeSessionInfo)

    var id: String {
        switch self {
        case .pane(let pane): return "pane-\(pane.id.uuidString)"
        case .dormant(let info): return "dormant-\(info.id)"
        }
    }

    var sessionID: String? {
        switch self {
        case .pane(let pane): return pane.sessionID
        case .dormant(let info): return info.id
        }
    }

    /// A blank pane's row: a draft, not yet a session (`PCodeBlankPane`).
    var isDraft: Bool {
        if case .pane(let pane) = self { return pane.isBlank }
        return false
    }
}

/// What a folder's "Hide Folder" item does (`PCodeProjectGroup.hideState`).
enum PCodeFolderHideState: Equatable {
    /// Hiding drops the folder now (or trims it to its starred sessions).
    case available
    /// Live panes (blank ones too) or running hosts would keep it listed: the item
    /// shows, disabled, with the count.
    case blocked(liveCount: Int)
    /// Already hidden, listed only for starred sessions: nothing left to hide.
    case hidden

    /// The menu title, which carries the reason when hiding is blocked.
    var menuTitle: String {
        guard case .blocked(let count) = self else { return "Hide Folder" }
        return "Hide Folder (\(count) session\(count == 1 ? "" : "s") still open)"
    }
}

/// One folder group in the sidebar: starred sessions float to the top, followed by open panes, detached hosts, and recent saved sessions.
struct PCodeProjectGroup: Identifiable {
    let path: String
    let openPanes: [PCodeSessionPane]
    /// Sessions listed as open with no process yet (`PCodeOpenRow.dormant`).
    let dormantSessions: [PCodeSessionInfo]
    /// `openPanes` and `dormantSessions`, in display order.
    let openRows: [PCodeOpenRow]
    let hostedSessions: [PCodeHostedSession]
    let recentSessions: [PCodeSessionInfo]
    /// Recent saved sessions in the folder beyond `recentSessions` ("Show more…").
    let remainingRecentCount: Int
    let starredSessionIDs: Set<String>
    let draftPaneIDs: Set<UUID>
    /// Resolved sidebar activity per row key (`PCodeSidebarRow.key`), combining live
    /// state, disk state, and error acknowledgments.
    let rowActivities: [String: PCodeSessionPane.Activity]
    /// The user hid the folder; it is listed only for what keeps it (`buildProjectGroups`).
    let isHidden: Bool

    init(
        path: String,
        openPanes: [PCodeSessionPane],
        dormantSessions: [PCodeSessionInfo] = [],
        openRows: [PCodeOpenRow]? = nil,
        hostedSessions: [PCodeHostedSession] = [],
        recentSessions: [PCodeSessionInfo],
        remainingRecentCount: Int = 0,
        starredSessionIDs: Set<String> = [],
        draftPaneIDs: Set<UUID>? = nil,
        rowActivities: [String: PCodeSessionPane.Activity] = [:],
        isHidden: Bool = false
    ) {
        self.path = path
        self.openPanes = openPanes
        self.dormantSessions = dormantSessions
        self.openRows = openRows ?? (openPanes.map(PCodeOpenRow.pane) + dormantSessions.map(PCodeOpenRow.dormant))
        self.hostedSessions = hostedSessions
        self.recentSessions = recentSessions
        self.remainingRecentCount = remainingRecentCount
        self.starredSessionIDs = starredSessionIDs
        self.draftPaneIDs = draftPaneIDs ?? Set(openPanes.filter(\.isBlank).map(\.id))
        self.rowActivities = rowActivities
        self.isHidden = isHidden
    }

    /// Every recent saved session in the folder, shown or not.
    var recentCount: Int { recentSessions.count + remainingRecentCount }

    var id: String { path }

    var name: String {
        if path == PCodeWorkspace.normalizePath(NSHomeDirectory()) { return "~" }
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? path : last
    }

    var abbreviatedPath: String { PCodeWorkspace.abbreviatePath(path) }

    var starredOpenPanes: [PCodeSessionPane] {
        openPanes.filter { pane in pane.sessionID.map(starredSessionIDs.contains) == true }
    }

    var unstarredOpenPanes: [PCodeSessionPane] {
        openPanes.filter { pane in pane.sessionID.map(starredSessionIDs.contains) != true }
    }

    private func isDraftRow(_ row: PCodeOpenRow) -> Bool {
        if case .pane(let pane) = row { return draftPaneIDs.contains(pane.id) }
        return false
    }

    var starredOpenRows: [PCodeOpenRow] {
        openRows.filter { !isDraftRow($0) && $0.sessionID.map(starredSessionIDs.contains) == true }
    }

    var unstarredOpenRows: [PCodeOpenRow] {
        openRows.filter { !isDraftRow($0) && $0.sessionID.map(starredSessionIDs.contains) != true }
    }

    /// Blank panes' rows, listed first in the folder.
    var draftOpenRows: [PCodeOpenRow] {
        openRows.filter(isDraftRow)
    }

    var starredHostedSessions: [PCodeHostedSession] {
        hostedSessions.filter { starredSessionIDs.contains($0.id) }
    }

    var unstarredHostedSessions: [PCodeHostedSession] {
        hostedSessions.filter { !starredSessionIDs.contains($0.id) }
    }

    var starredRecentSessions: [PCodeSessionInfo] {
        recentSessions.filter { starredSessionIDs.contains($0.id) }
    }

    var unstarredRecentSessions: [PCodeSessionInfo] {
        recentSessions.filter { !starredSessionIDs.contains($0.id) }
    }

    /// What "Hide Folder" can do. Live panes and running hosts keep a folder listed, so
    /// they block it (and say so). Dormant rows don't: hiding closes them
    /// (`removeFolder`). Starred sessions don't either: a hidden folder still lists
    /// those, and only those. Opening or creating a session in a hidden folder un-hides it.
    var hideState: PCodeFolderHideState {
        let live = openPanes.count + hostedSessions.count
        if live > 0 { return .blocked(liveCount: live) }
        return isHidden && dormantSessions.isEmpty ? .hidden : .available
    }

    private func resolvedActivity(for row: PCodeSidebarRow) -> PCodeSessionPane.Activity {
        if let resolved = rowActivities[row.key] { return resolved }
        switch row {
        case .pane(let pane): return pane.activity
        case .hosted(let hosted): return hosted.activity
        case .dormant(let info), .recent(let info):
            return PCodeSidebarStatus.diskActivity(status: info.status, isHostAlive: false, isLockHeld: false)
        }
    }

    struct ActivityCounts {
        var waiting = 0
        var failed = 0
        var running = 0

        func description(unread: Int, collapsed: Bool) -> String {
            var parts = [collapsed ? "Collapsed" : "Expanded"]
            if waiting > 0 { parts.append("\(waiting) waiting for input") }
            if failed > 0 { parts.append("\(failed) failed or incomplete") }
            if unread > 0 { parts.append(PCodeUnread.countDescription(unread)) }
            if running > 0 { parts.append("\(running) running") }
            return parts.joined(separator: ", ")
        }
    }

    var activityCounts: ActivityCounts {
        var counts = ActivityCounts()
        func count(_ row: PCodeSidebarRow) {
            switch resolvedActivity(for: row) {
            case .waiting: counts.waiting += 1
            case .failed: counts.failed += 1
            case .running: counts.running += 1
            case .idle: break
            }
        }
        for row in openRows { count(PCodeSidebarRow(row)) }
        for hosted in hostedSessions { count(.hosted(hosted)) }
        for recent in recentSessions { count(.recent(recent)) }
        return counts
    }

    var hasRunning: Bool { activityCounts.running > 0 }
    var hasWaiting: Bool { activityCounts.waiting > 0 }
    var hasFailed: Bool { activityCounts.failed > 0 }

    /// Whether the folder currently has at least one open, dormant, or detached live-hosted session.
    var isActive: Bool {
        !openRows.isEmpty || !hostedSessions.isEmpty
    }

    /// Aggregate activity across all rows in the folder.
    var activity: PCodeSessionPane.Activity? {
        let counts = activityCounts
        if counts.waiting > 0 { return .waiting }
        if counts.running > 0 { return .running }
        if counts.failed > 0 { return .failed }
        if isActive { return .idle }
        return nil
    }

    /// Every session row in the folder, in the order the sidebar draws them: starred
    /// first, then open, hosted and recent.
    var visualRows: [PCodeSidebarRow] {
        draftOpenRows.map(PCodeSidebarRow.init)
            + starredOpenRows.map(PCodeSidebarRow.init)
            + starredHostedSessions.map(PCodeSidebarRow.hosted)
            + starredRecentSessions.map(PCodeSidebarRow.recent)
            + unstarredOpenRows.map(PCodeSidebarRow.init)
            + unstarredHostedSessions.map(PCodeSidebarRow.hosted)
            + unstarredRecentSessions.map(PCodeSidebarRow.recent)
    }

    /// Whether `row` has a response not yet read: a pane keeps its own flag (it may
    /// have no session ID yet), the rest go by the workspace's persisted IDs.
    static func isUnread(_ row: PCodeSidebarRow, unseenIDs: Set<String>) -> Bool {
        switch row {
        case .pane(let pane): return pane.unseen
        case .dormant(let info), .recent(let info): return unseenIDs.contains(info.id)
        case .hosted(let hosted): return unseenIDs.contains(hosted.id)
        }
    }

    /// How many sessions in the folder, open, hosted, or saved, have an unread response.
    func unreadCount(_ unseenIDs: Set<String>) -> Int {
        var count = 0
        for row in openRows {
            switch row {
            case .pane(let pane): if pane.unseen { count += 1 }
            case .dormant(let info): if unseenIDs.contains(info.id) { count += 1 }
            }
        }
        if !unseenIDs.isEmpty {
            for hosted in hostedSessions where unseenIDs.contains(hosted.id) { count += 1 }
            for recent in recentSessions where unseenIDs.contains(recent.id) { count += 1 }
        }
        return count
    }
}

/// One candidate project/directory in the unified Command Center / launcher.
struct PCodeDirectoryCandidate: Identifiable, Hashable {
    let path: String
    let name: String
    let abbreviatedPath: String
    let openCount: Int
    let recentCount: Int
    let isCurrent: Bool
    let isPinned: Bool
    let isRawPath: Bool

    var id: String { isRawPath ? "raw:\(path)" : path }
}

final class PCodeWorkspace: ObservableObject {
    @Published private(set) var panes: [PCodeSessionPane] = [] {
        didSet {
            MainActor.assumeIsolated {
                guard browserRegistry.started else { return }
                for pane in oldValue where !panes.contains(where: { $0 === pane }) {
                    pane.browserStore.retireTabs(to: globalBrowserStore)
                    if browserFocusStore === pane.browserStore { browserFocusStore = nil }
                }
                browserRegistry.sync(workspace: self)
            }
            syncDetachedHostStatuses()
            publishHistory()
        }
    }
    /// Sessions listed as open with no pcode running for them: not yet shown
    /// since launch (lazy restore) or hibernated while idle in the background.
    /// Selecting one starts it in a pane (`wake`).
    @Published private(set) var dormant: [PCodeSessionInfo] = [] {
        didSet {
            syncDetachedHostStatuses()
            publishHistory()
        }
    }
    /// When the user last had each open session on screen: selected, or shown until it
    /// hibernated. With the session's own `updated`, it decides when a dormant row
    /// expires (`expiredOpenIDs`).
    private var openTouched: [String: Date] =
        (UserDefaults.standard.dictionary(forKey: PCodeWorkspace.openTouchedKey) as? [String: Date]) ?? [:]
    {
        didSet { UserDefaults.standard.set(openTouched, forKey: Self.openTouchedKey) }
    }
    /// Sessions open here, live or dormant.
    var openSessionIDs: Set<String> {
        Set(panes.compactMap(\.sessionID)).union(dormant.map(\.id))
    }
    @Published var selected: UUID? {
        didSet {
            if selected != oldValue {
                pendingSplit = nil
                if selected == alongsideID || selected == nil { alongsideID = nil }
            }
        }
    }
    @Published var alongsideID: UUID?
    private var pendingSplit: String?
    var alongsidePane: PCodeSessionPane? {
        guard let alongsideID, alongsideID != selected else { return nil }
        return panes.first { $0.id == alongsideID }
    }

    func dismissAlongside() {
        alongsideID = nil
        selectedPane?.focusInput()
    }

    /// When true (and not popped out), shows the Browser full-width in the main window.
    @Published var showingGlobalBrowser = false {
        didSet {
            if showingGlobalBrowser { peekPromotion = nil }
        }
    }
    /// When true, `globalBrowserStore` is hosted in its own detached macOS window.
    @Published var isGlobalBrowserPoppedOut = false
    /// Active tabs and stores mounted in the global Browser's split view (empty when unsplit).
    @Published private(set) var globalBrowserSplitState = PCodeGlobalBrowserSplitState()
    var globalBrowserSplitTabIDs: Set<UUID> { globalBrowserSplitState.tabIDs }
    var globalBrowserSplitStoreIDs: Set<UUID> { globalBrowserSplitState.storeIDs }
    @MainActor lazy var browserRegistry = PCodeBrowserRegistry()
    @Published var browserFocusStore: PCodeInspectorBrowserStore?

    var browserCurrentProjectPath: String? {
        selectedPane.map { projectPath(for: $0) }
    }
    /// The Browser's ⌘T palette (⌃⌘G starts it in tab mode), and which window shows it.
    @Published var browserPalette: PCodeBrowserPaletteRequest?
    private var _globalBrowserStore: PCodeInspectorBrowserStore?
    /// The projectless browser assistant (`BrowserAssistantPanel`); its process starts on first use.
    @MainActor lazy var browserAssistant = PCodeBrowserAssistant(source: .init(
        stores: { [weak self] in self?.assistantBrowserStores ?? [] },
        currentTabID: { [weak self] in self?.displayedBrowserStore.activeTab.id }
    ))
    private var globalBrowserWindowController: PCodeGlobalBrowserWindowController?
    /// Persistent global Conductor pane (kept outside `panes` so it never lists in the sidebar).
    @Published private(set) var conductorPane: PCodeSessionPane? {
        didSet { syncKeepAwake() }
    }
    /// When true (and not popped out), shows the Conductor side card in `detailPane`.
    @Published var showingConductor = false
    /// When true, Conductor is hosted in its own detached macOS window.
    @Published var isConductorPoppedOut = false
    /// Width fraction of the docked Conductor side card (persisted across drags/launches).
    @Published var conductorWidthFraction: CGFloat = PCodeConductorLayout.loadFraction()
    /// Passthrough view tracking the docked Conductor card's bounds for Full Keyboard Access focus checks.
    weak var conductorCardBoundsView: NSView?
    /// Temporarily suppresses `select(_:)` auto-focus when a Conductor RPC switches sessions in split mode.
    private var suppressNextSelectFocus = false
    /// Active scope for Conductor queries (`All projects` vs `Current project`).
    @Published var conductorScope: PCodeConductorScope = PCodeConductor.loadScope()
    /// Explicitly chosen project path in Conductor's project dropdown (scoped to `conductorProfileID`).
    @Published var conductorSelectedProjectPath: String?
    /// Project whose activity disclosure is open in the docked or popped-out Conductor.
    @Published var expandedCoordinationPath: String?
    /// Account profile ID used by Conductor (defaults to Default profile).
    @Published var conductorProfileID: UUID = PCodeConductor.loadProfileID()
    private var conductorWindowController: PCodeConductorWindowController?
    private var conductorCancellable: AnyCancellable?
    private var conductorProfileSwitchGeneration: UInt64 = 0
    private var conductorStoppingSessionIDs: Set<String> = []
    private var conductorStopWaiters: [String: [() -> Void]] = [:]
    private var conductorPendingStopSessionID: String?
    private weak var conductorPreviousResponder: NSResponder?
    /// What the sidebar shows of `allHistory`, newest first: every starred,
    /// unseen, open, and hosted session, plus each project's newest `recentLimit`
    /// others (`remainingRecentCounts` counts the rest).
    @Published private(set) var history: [PCodeSessionInfo] = []
    /// Per project, how many recent sessions `history` leaves out.
    @Published private(set) var remainingRecentCounts: [String: Int] = [:]
    /// Every saved session with a turn (or a live host), newest first. Not
    /// published: the sidebar redraws from its slice, `history`.
    private(set) var allHistory: [PCodeSessionInfo] = [] {
        didSet {
            historyByID = Dictionary(allHistory.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }
    /// Archived sessions (`archived_at` in `session.json`), newest first: the
    /// Archived Sessions sheet lists them; nothing else in the app does.
    @Published private(set) var archivedHistory: [PCodeSessionInfo] = []
    /// Whether the Archived Sessions sheet is up.
    @Published var showingArchivedSessions = false
    /// Sessions a live host held at the last history load.
    private var hostedAtLastLoad: Set<String> = []
    /// Live background hosts not currently open in a pane, published only when the detached subset changes.
    @Published private(set) var detachedHostStatuses: [String: PCodeHostStatus] = [:] {
        didSet {
            if Set(detachedHostStatuses.keys) != Set(oldValue.keys) { publishHistory() }
        }
    }
    private var allHostStatuses: [String: PCodeHostStatus] = [:]
    private var historyByID: [String: PCodeSessionInfo] = [:]
    private var hostWatcherSubscription: AnyCancellable?
    let taskWatcher = PCodeTaskWatcher()
    private var taskWatcherSubscription: AnyCancellable?
    let notificationWatcher = PCodeNotificationWatcher()
    @Published private(set) var trafficCues: [String: PCodeSessionTraffic.Cue] = [:]
    /// Active `notify_user` attention flags persisted per session (`attention.json`).
    @Published private(set) var sessionAttention: [String: PCodeSessionAttention] = [:] {
        didSet {
            // Covers dismiss/reply, a new turn, and removals discovered by history reload.
            for (id, old) in oldValue where sessionAttention[id]?.id != old.id {
                MainActor.assumeIsolated { notificationWatcher.resolve(sessionID: id, id: old.id) }
            }
        }
    }
    /// Monotonic generation bumped on live `handleNotificationEvent` / `dismissAttention`
    /// so an overlapping `reloadHistory` merges instead of clobbering newer state.
    private var attentionGeneration: UInt64 = 0
    /// Event IDs dismissed in memory (by session ID) so an overlapping disk scan cannot resurrect them.
    private var dismissedAttentionIDs: [String: String] = [:]
    /// Timestamps of recent live kqueue attention arrivals (guards against polling-lag wipes).
    private var liveAttentionReceivedAt: [String: Date] = [:]
    @Published private(set) var tasksByProject: [String: [PCodeTask]] = [:]
    let scheduleWatcher = PCodeScheduleWatcher()
    private var scheduleWatcherSubscription: AnyCancellable?
    /// Scheduled prompts per project folder, as `pcode schedules` last wrote them.
    @Published private(set) var schedulesByProject: [String: [PCodeSchedule]] = [:]
    /// The schedule each run session (or a schedule's target session) belongs to, by session ID.
    private var scheduleTitlesBySession: [String: String] = [:]
    @Published var editingSchedule: PCodeScheduleEditTarget?
    @Published var collapsedScheduleFolders: Set<String> = []
    /// Run sessions already handed to `--archive-session`, so a refusal is not retried all day.
    private var archivedScheduleRuns = Set<String>()
    /// Tests build workspaces over the real state directories: they must never fire a schedule.
    private static let firesSchedules = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    private lazy var scheduleTicker = PCodeScheduleTicker { project, done in
        DispatchQueue.global(qos: .utility).async {
            let dir = FileManager.default.fileExists(atPath: project) ? project : NSHomeDirectory()
            _ = PCodeNativeCommands.runPcode(["schedules", "run-due", "-C", project], directory: dir, timeout: 60)
            DispatchQueue.main.async(execute: done)
        }
    }
    @Published var showingBoard = false {
        didSet {
            if showingBoard { peekPromotion = nil }
        }
    }
    @Published var boardProjectPath: String?
    @Published var boardSearch = ""
    private var boardProbes = Set<String>()
    private var boardCheckedAt: [String: Date] = [:]
    private var boardProbePolicies: [String: PCodeCompletionPolicy] = [:]
    @Published var showingQuickAddTask = false
    @Published var quickAddProjectPath: String?
    @Published var editingTask: PCodeTaskEditTarget?
    /// Unsent text in a backlog task's start box (Peek or popup), by task ID. Not published:
    /// each box reads it once when it appears.
    var taskStartDrafts: [String: String] = [:]
    @Published var expandedBacklogFolders: Set<String> = []
    /// Tasks taken in a blank pane before its session ID was created; bound on first report.
    private var pendingTakenTasks: [UUID: [(project: String, taskID: String)]] = [:]

    let ghostty: Ghostty.App
    let peek = PCodePeekController()
    /// Dedicated publisher for `peek.target` so sidebar rows can outline the peeked item
    /// without firing `PCodeWorkspace.objectWillChange`.
    let peekTargetMirror: PCodePeekTargetMirror
    /// The sidebar row a click chose, highlighted ahead of its session being shown.
    let pendingSelection = PCodePendingSelection()
    /// Transient handoff when a peeked session is clicked/opened into the active scrollback.
    @Published private(set) var peekPromotion: PCodePeekPromotion?
    let usageStore = PCodeUsageStore(routing: { .shared })

    func clearPeekPromotion(token: UUID) {
        if peekPromotion?.token == token {
            peekPromotion = nil
        }
    }
    let sessionSearch = PCodeSessionSearchModel()
    /// The sidebar shows session search instead of the project list.
    @Published private(set) var sessionSearchActive = false
    @Published var usagePopoverShown = false

    func toggleUsagePopover() {
        usagePopoverShown.toggle()
    }

    func showUsagePopover() {
        usagePopoverShown = true
    }
    /// Whether the workspace window is on screen; set by its controller.
    var windowVisible: () -> Bool = { false }
    /// The same, for SwiftUI views (`pcodeWindowOnScreen`); kept current by `syncOcclusion`.
    let windowVisibility = PCodeWindowVisibility()
    /// The workspace window, for confirmation sheets; set by its controller.
    weak var window: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var typographySizeSubscription: AnyCancellable?
    private var ghosttyOverrideSubscription: AnyCancellable?
    private var lastTypographySize: Double = PCodeTypography.shared.size
    private static let openKey = "PCodeWorkspaceOpenSessions"
    private static let openTouchedKey = "PCodeWorkspaceOpenTouched"
    /// A one-time copy of the open list from before open sessions expired (`sweepExpiredOpen`).
    private static let openBackupKey = "PCodeWorkspaceOpenSessions.backupPreExpiry"
    private static let selectedKey = "PCodeWorkspaceSelectedSession"
    private static let unseenKey = "PCodeWorkspaceUnseenSessions"
    private static let lastSeenKey = "PCodeWorkspaceLastSeenPositions"
    private static let lastSeenTurnsKey = "PCodeWorkspaceLastSeenTurns"
    private static let lastSeenTurnsSeededKey = "PCodeWorkspaceLastSeenTurnsSeeded"
    private static let stoppedUnseenAbsorbedKey = "PCodeWorkspaceStoppedUnseenAbsorbed"
    private static let hostUnseenDismissedKey = "PCodeWorkspaceHostUnseenDismissed"
    private static let acknowledgedFailuresKey = "PCodeWorkspaceAcknowledgedFailures"
    private static let failuresSeededKey = "PCodeWorkspaceFailuresSeeded"

    /// Sessions whose latest response hasn't been looked at in this app.
    @Published private(set) var unseenIDs: Set<String> = Set(
        UserDefaults.standard.stringArray(forKey: PCodeWorkspace.unseenKey) ?? []
    ) {
        didSet {
            if unseenIDs != oldValue {
                for id in oldValue.subtracting(unseenIDs) {
                    resolveAlerts(sessionID: id, kinds: ["failed", "completed"])
                }
                UserDefaults.standard.set(Array(unseenIDs), forKey: Self.unseenKey)
                publishHistory()
            }
        }
    }

    /// Sessions whose `session.json` says `"running"` without a live host, where `.lock`
    /// is still held (e.g. a plain CLI `pcode` session mid-turn). Probed off-main in `reloadHistory`.
    @Published private(set) var lockedRunningIDs: Set<String> = []

    /// Failures explicitly cleared by the user (or seeded on first migration), keyed by
    /// session ID -> `PCodeSidebarStatus.failureToken(turns:status:)`.
    @Published private(set) var acknowledgedFailures: [String: String] =
        (UserDefaults.standard.dictionary(forKey: PCodeWorkspace.acknowledgedFailuresKey) as? [String: String]) ?? [:] {
        didSet {
            if acknowledgedFailures != oldValue {
                UserDefaults.standard.set(acknowledgedFailures, forKey: Self.acknowledgedFailuresKey)
                publishHistory()
            }
        }
    }

    private var failuresSeeded: Bool = UserDefaults.standard.bool(forKey: PCodeWorkspace.failuresSeededKey) {
        didSet {
            if failuresSeeded != oldValue {
                UserDefaults.standard.set(failuresSeeded, forKey: Self.failuresSeededKey)
            }
        }
    }

    /// Per session, the highest completed turn count (`session.json.turns`) the user has seen.
    /// Drives unread detection across restarts and host idle-stops.
    private var lastSeenTurns: [String: Int] =
        (UserDefaults.standard.dictionary(forKey: PCodeWorkspace.lastSeenTurnsKey) as? [String: Int]) ?? [:] {
        didSet {
            if lastSeenTurns != oldValue {
                UserDefaults.standard.set(lastSeenTurns, forKey: Self.lastSeenTurnsKey)
            }
        }
    }

    private var lastSeenTurnsSeeded: Bool = UserDefaults.standard.bool(forKey: PCodeWorkspace.lastSeenTurnsSeededKey) {
        didSet {
            if lastSeenTurnsSeeded != oldValue {
                UserDefaults.standard.set(lastSeenTurnsSeeded, forKey: Self.lastSeenTurnsSeededKey)
            }
        }
    }

    /// `hosts/stopped/<session_id>.json` timestamps already absorbed into `unseenIDs`,
    /// so marking read doesn't re-trigger unread while the stopped file remains for CLI `/attach`.
    private var stoppedUnseenAbsorbed: [String: Double] =
        (UserDefaults.standard.dictionary(forKey: PCodeWorkspace.stoppedUnseenAbsorbedKey) as? [String: Double]) ?? [:] {
        didSet {
            if stoppedUnseenAbsorbed != oldValue {
                UserDefaults.standard.set(stoppedUnseenAbsorbed, forKey: Self.stoppedUnseenAbsorbedKey)
            }
        }
    }

    /// Per session, how much of its transcript the user had seen when they last left
    /// it read (`PCodeNewDivider.Position`, encoded), for the transcript's "New" divider.
    private var lastSeenPositions: [String: String] =
        (UserDefaults.standard.dictionary(forKey: PCodeWorkspace.lastSeenKey) as? [String: String]) ?? [:] {
        didSet {
            if lastSeenPositions != oldValue {
                UserDefaults.standard.set(lastSeenPositions, forKey: Self.lastSeenKey)
            }
        }
    }

    /// The sidebar lists only unread sessions, flat. Not kept across launches.
    @Published var unreadFilterOn = false {
        didSet { if unreadFilterOn != oldValue { unreadFilterSticky = nil } }
    }
    /// The row opened from the filtered list, kept there until another is selected.
    @Published private(set) var unreadFilterSticky: String?
    /// How the sidebar groups sessions: status sections (default), project folders, or none.
    @Published var sidebarGroupMode: PCodeSidebarGroupMode = {
        if let raw = UserDefaults.standard.string(forKey: PCodeWorkspace.sidebarGroupModeKey),
           let parsed = PCodeSidebarGroupMode(rawValue: raw) {
            return parsed
        }
        return .status
    }() {
        didSet {
            if sidebarGroupMode != oldValue {
                UserDefaults.standard.set(sidebarGroupMode.rawValue, forKey: Self.sidebarGroupModeKey)
                statusGroupSticky = nil
                publishHistory()
            }
        }
    }
    /// Whether rows sit in status sections (Inbox, Running, ...), where the selected row is
    /// pinned in place so reading it does not move it.
    var showsStatusSections: Bool {
        sidebarGroupMode == .status || (sidebarGroupMode == .project && sidebarSortMode == .byStatus)
    }
    /// How sessions are grouped inside each folder: by status (default) or classic order.
    @Published var sidebarSortMode: PCodeSidebarSortMode = {
        if let raw = UserDefaults.standard.string(forKey: PCodeWorkspace.sidebarSortModeKey),
           let parsed = PCodeSidebarSortMode(rawValue: raw) {
            return parsed
        }
        return .byStatus
    }() {
        didSet {
            if sidebarSortMode != oldValue {
                UserDefaults.standard.set(sidebarSortMode.rawValue, forKey: Self.sidebarSortModeKey)
                statusGroupSticky = nil
            }
        }
    }
    /// Preserve selected requests and failures, but not ordinary unread replies.
    @Published private(set) var statusGroupSticky: PCodeSidebarStickyRow?
    /// Keep Idle recency across pane hibernation without bumping ordinary revisits.
    private var unreadOpenedAt: [String: Date] = [:]
    /// Tracks when each row entered `.running` or `.waiting` for stable start-order sorting.
    private var activityTracker = PCodeSidebarActivityTracker()
    /// Bumped when Next/Previous Unread finds nothing, so the sidebar menu can nudge.
    @Published private(set) var nothingUnreadSignal = 0
    /// Since when the selected pane has been continuously viewed, for the read dwell.
    private var viewedSince: Date?
    private var dwellWork: DispatchWorkItem?
    /// Hosts whose `unseen` flag the user answered with Mark as Read, keyed by
    /// `sessionID -> "<hostID>:<turns>"`: the flag stays up until someone attaches, so
    /// persist dismissals across app restarts and host idle-stops without colliding across hosts.
    private var hostUnseenDismissed: [String: String] =
        (UserDefaults.standard.dictionary(forKey: PCodeWorkspace.hostUnseenDismissedKey) as? [String: String]) ?? [:] {
        didSet {
            if hostUnseenDismissed != oldValue {
                UserDefaults.standard.set(hostUnseenDismissed, forKey: Self.hostUnseenDismissedKey)
            }
        }
    }
    private var badgeSubscription: AnyCancellable?

    init(ghostty: Ghostty.App) {
        self.ghostty = ghostty
        self.peekTargetMirror = PCodePeekTargetMirror(peek: peek)
        PCodeStartupTrace.mark("workspace init")
        PCodeWorkspaceMode.warmLoginShellCache()
        typographySizeSubscription = PCodeTypography.shared.$size
            .map(PCodeTypography.clampSize)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] newSize in
                guard let self else { return }
                let apply = {
                    let delta = Int((newSize - self.lastTypographySize).rounded())
                    self.lastTypographySize = newSize
                    guard delta != 0 else { return }
                    self.applyFontSizeDelta(delta, reset: newSize == PCodeTypography.defaultSize)
                }
                if Thread.isMainThread {
                    apply()
                } else {
                    DispatchQueue.main.async(execute: apply)
                }
            }
        ghosttyOverrideSubscription = PCodeTypography.shared.ghosttyOverridePublisher
            .sink { [weak self] _ in
                self?.ghostty.reloadConfig()
            }
        // Anything the sidebar redraws for can change the unread count.
        badgeSubscription = objectWillChange
            .debounce(for: .milliseconds(120), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateDockBadge() }
        peek.onTargetChange = { [weak self] in
            guard let self else { return }
            // A peeked pane was on screen too (stamped as the peek starts and ends).
            if let previous = self.lastPeekedPaneID, let pane = self.panes.first(where: { $0.id == previous }) {
                pane.lastShownAt = Date()
            }
            self.lastPeekedPaneID = self.peek.target?.paneID
            if let id = self.lastPeekedPaneID, let pane = self.panes.first(where: { $0.id == id }) {
                pane.lastShownAt = Date()
            }
            self.syncOcclusion()
            if !self.peek.isShowing {
                self.scheduleSidebarHideIfPointerOutside()
                // Put a peeked pane back at the size it will have when shown.
                self.schedulePresize()
            }
        }
        peek.windowProvider = { [weak self] in self?.window }
        peek.canOpenOnHover = { [weak self] in
            guard let self else { return false }
            return self.menuTrackingDepth == 0 && !self.isConductorSplitOverlay
        }
        peek.handleEscape = { [weak self] in
            guard let self else { return .dismissPeek }
            if let win = self.window,
               let input = win.firstResponder as? NSTextInputClient,
               input.hasMarkedText() {
                return .passThrough
            }
            if let paneID = self.peek.target?.paneID,
               let pane = self.panes.first(where: { $0.id == paneID }),
               let composer = pane.composer {
                if composer.completion.isOpen {
                    composer.completion.close()
                    return .consumed
                }
                if composer.modelPopover != nil {
                    composer.dismissModelPopover()
                    return .consumed
                }
                if composer.filePicker != nil {
                    composer.dismissFilePicker()
                    return .consumed
                }
                if composer.transcript.dismissFindBar() {
                    return .consumed
                }
                if composer.btwCompletion.isOpen {
                    composer.btwCompletion.dismiss()
                    return .consumed
                }
                if composer.btwPopoverOpen {
                    return .passThrough
                }
                if composer.btwDrawer.isOpen {
                    composer.closeBtw()
                    return .consumed
                }
                if composer.uiPopoverOpenCount > 0 {
                    return .passThrough
                }
            }
            if let win = self.window,
               let children = win.childWindows,
               children.contains(where: { $0.isVisible && ($0.className.contains("Popover") || $0 is PCodeFloatingPanel) }) {
                return .passThrough
            }
            return .dismissPeek
        }
        peek.onRestoreFocus = { [weak self] in
            guard let self, !self.showingDirectoryPicker,
                  self.window?.isKeyWindow == true,
                  let pane = self.selectedPane
            else { return }
            DispatchQueue.main.async { pane.focusInput() }
        }
        let center = NotificationCenter.default
        // Ensure menu tracking observers are installed before the first sidebar hover/menu click.
        _ = PCodeMenuTracking.shared
        observers.append(center.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.menuTrackingDepth += 1
            self.cancelSidebarHide()
        })
        observers.append(center.addObserver(
            forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.menuTrackingDepth = max(0, self.menuTrackingDepth - 1)
            self.scheduleSidebarHideIfPointerOutside()
        })
        observers.append(center.addObserver(
            forName: NSWindow.didEndSheetNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, let sheetWindow = note.object as? NSWindow,
                  sheetWindow === self.window else { return }
            self.scheduleSidebarHideIfPointerOutside()
        })
        observers.append(center.addObserver(
            forName: Ghostty.Notification.ghosttyCloseSurface, object: nil, queue: .main
        ) { [weak self] note in
            guard let view = note.object as? Ghostty.SurfaceView else { return }
            let processAlive = note.userInfo?["process_alive"] as? Bool ?? false
            // Posted from inside the surface's own close callback, which is
            // still using it: free it (or ask about it) on the next turn.
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view else { return }
                self.surfaceClosed(view, processAlive: processAlive)
            }
        })
        observers.append(center.addObserver(
            forName: PCodeWorkspace.sessionChanged, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, let view = note.object as? Ghostty.SurfaceView,
                  let pane = self.panes.first(where: { $0.surface === view }) else { return }
            self.sessionReported(pane, sessionID: view.pcodeSession, hostID: view.pcodeHost)
        })
        observers.append(center.addObserver(
            forName: PCodeProfileStore.profileWillBeDeletedNotification,
            object: PCodeProfileStore.shared,
            queue: nil
        ) { [weak self] note in
            guard let self, let deletedID = note.userInfo?["profileID"] as? UUID else { return }
            MainActor.assumeIsolated {
                if self.conductorProfileID == deletedID {
                    self.setConductorProfile(PCodeProfile.defaultID)
                }
            }
        })
        hostWatcherSubscription = PCodeHostWatcher.shared.$statuses
            .receive(on: DispatchQueue.main)
            .sink { [weak self] statuses in
                self?.handleHostStatusesUpdate(statuses)
            }
        taskWatcherSubscription = taskWatcher.$itemsByProject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] map in
                guard let self, self.tasksByProject != map else { return }
                self.tasksByProject = map
            }
        scheduleWatcherSubscription = scheduleWatcher.$itemsByProject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] map in
                self?.schedulesChanged(map)
            }
        if Self.firesSchedules { scheduleTicker.start() }
        notificationWatcher.onTraffic = { [weak self] event in
            MainActor.assumeIsolated {
                self?.showTraffic(event)
            }
        }
        notificationWatcher.onEvent = { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleNotificationEvent(event)
            }
        }
        notificationWatcher.isForeground = { [weak self] in
            NSApp.isActive && !NSApp.isHidden && self?.window?.isMiniaturized == false
        }
        notificationWatcher.isViewingSession = { [weak self] sessionID in
            guard let self, !self.showingBoard, !self.isConductorSplitOverlay,
                  !self.isGlobalBrowserFullWidth,
                  let pane = self.selectedPane, pane.sessionID == sessionID else { return false }
            return self.isViewed(pane)
        }
        notificationWatcher.onOpenSession = { [weak self] event in
            MainActor.assumeIsolated {
                self?.openSessionFromNotification(sessionID: event.sessionID, workspacePath: event.workspace)
            }
        }
        notificationWatcher.onPeek = { [weak self] event in
            guard let self else { return }
            if let pane = self.panes.first(where: { $0.sessionID == event.sessionID }) {
                self.peek.peekFromMenu(self.peekTarget(for: pane))
            } else if let info = self.notificationInfo(sessionID: event.sessionID) {
                self.peek.peekFromMenu(self.peekTarget(for: info))
            }
        }
        notificationWatcher.onSendReply = { [weak self] event, answer, inline in
            await self?.replyToSessionAttention(event, answer: answer, inline: inline) ?? false
        }
        MainActor.assumeIsolated { notificationWatcher.start() }
        reconcileTimer = Timer.scheduledTimer(
            withTimeInterval: Self.reconcileInterval, repeats: true
        ) { [weak self] _ in
            // Scheduled on the main run loop.
            MainActor.assumeIsolated { self?.reconcilePanes() }
        }
        // A backstop, not a deadline: let the system batch its wakeups.
        reconcileTimer?.tolerance = 1
    }

    /// pcode reported the session and host a pane holds: from its terminal
    /// (`pcode;session;...`), or from a native composer's host.
    func sessionReported(_ pane: PCodeSessionPane, sessionID: String?, hostID: String?) {
        if let sessionID, !sessionID.isEmpty, let pendingList = pendingTakenTasks.removeValue(forKey: pane.id) {
            var reloaded = Set<String>()
            for pending in pendingList {
                _ = try? PCodeTaskStore.bindSession(sessionID, id: pending.taskID, projectPath: pending.project)
                if reloaded.insert(pending.project).inserted {
                    taskWatcher.reload(projectPath: pending.project)
                }
            }
        }
        let old = pane.sessionID
        pane.sessionID = sessionID
        // `/new` or `/resume` swapped sessions: the previous one's response time, label and lineage no longer apply.
        if let old, old != sessionID {
            pane.clearLastResponseDate()
            pane.openedLabel = nil
            pane.forkedFrom = nil
            if sessionID == nil { pane.resetSessionStartedAt() }
        }
        pane.hostID = hostID
        if let hostID { pane.lastHostID = hostID }
        pane.noteSessionReported()
        sessionIDChanged(pane, from: old)
        syncDetachedHostStatuses()
        saveOpen()
        if pane.id == selected { saveSelected() }
        scheduleHistoryReload()
    }

    private var reconcileTimer: Timer?
    private static let reconcileInterval: TimeInterval = 5
    /// How often the reconcile tick rereads saved sessions. History otherwise
    /// reloads only on this window's own events, so sessions updated elsewhere
    /// (a terminal, another window, a worker) went missing or kept a stale age.
    private static let historyReconcileInterval: TimeInterval = 30
    private var lastHistoryReload = Date.distantPast
    /// How long a new pane's pcode gets to start before its terminal is judged.
    private static let reconcileGrace: TimeInterval = 10

    /// Close panes whose pcode has exited when their close never arrived.
    ///
    /// A pane normally closes on Ghostty's close-surface notification, and the
    /// sidebar lists every pane as open. When that notification is lost, the
    /// pane outlives its process: an empty transcript, listed as open forever
    /// and reopened on the next launch. This backstop checks each terminal
    /// directly rather than trusting the event.
    @MainActor
    func reconcilePanes(now: Date = Date()) {
        let dead = panes.filter { pane in
            // A native pane has no terminal process to judge; its composer watches the host.
            guard let surface = pane.surface else { return false }
            return now.timeIntervalSince(pane.createdAt) > Self.reconcileGrace && Self.processGone(surface)
        }
        dead.forEach(close)
        hibernateIdlePanes(now: now)
        // Nobody sees the sidebar while the window is hidden; `syncOcclusion`
        // reloads when it shows again. Keep polling while unhosted CLI locks are
        // held so Keep Awake releases promptly once they finish with the display off.
        if (windowVisibility.onScreen || !lockedRunningIDs.isEmpty),
           now.timeIntervalSince(lastHistoryReload) >= Self.historyReconcileInterval {
            reloadHistory()
        }
    }

    // MARK: Hibernation

    /// `defaults write <app id> PCodeHibernateMinutes -float <n>`: how long a
    /// pane may sit idle out of sight before its pcode is stopped (0: never).
    /// Short because a host and its `claude` children hold 400 MB or more, and
    /// waking one forks from the spare in about 0.1 s.
    static var hibernateMinutes: Double {
        UserDefaults.standard.object(forKey: "PCodeHibernateMinutes") as? Double ?? 5
    }

    /// `defaults write <app id> PCodeLazyRestore -bool false` starts every
    /// reopened session at launch, as before, instead of when first selected.
    static var lazyRestore: Bool {
        UserDefaults.standard.object(forKey: "PCodeLazyRestore") as? Bool ?? true
    }

    /// Whether a pane out of sight should be hibernated: nothing it shows or
    /// runs would be lost. `work` is nil when the pane can't tell. Pure, for tests.
    static func shouldHibernate(
        hiddenFor: TimeInterval,
        after: TimeInterval,
        ready: Bool,
        activity: PCodeSessionPane.Activity,
        hostState: String?,
        work: PCodePaneWork?,
        hasShell: Bool,
        turns: Int
    ) -> Bool {
        guard after > 0, hiddenFor >= after, ready, activity == .idle, !hasShell else { return false }
        // A session with no turn would be deleted by its host on the way out.
        guard turns > 0, hostState == "idle" else { return false }
        return work?.isQuiet == true
    }

    /// Stop pcode in panes left idle out of sight, keeping them listed as open.
    @MainActor
    private func hibernateIdlePanes(now: Date) {
        guard !restarting, hasRestored else { return }
        let after = Self.hibernateMinutes * 60
        let peeked = peek.target?.paneID
        for pane in panes {
            if pane.id == selected || pane.id == peeked || pane.id == alongsideID {
                pane.lastShownAt = now
                noteShown(pane)
                continue
            }
            guard !pane.hibernating,
                  Self.shouldHibernate(
                    hiddenFor: now.timeIntervalSince(pane.lastShownAt),
                    after: after,
                    ready: pane.isReady,
                    activity: pane.activity,
                    hostState: pane.hostStatus?.state,
                    work: pane.work,
                    hasShell: pane.shell != nil,
                    turns: info(for: pane)?.turns ?? 0)
            else { continue }
            hibernate(pane)
        }
    }

    /// Have the host stop once this pane lets go (`release`), then let go:
    /// the pane becomes a dormant row that `wake` starts again.
    @MainActor
    private func hibernate(_ pane: PCodeSessionPane) {
        guard let sessionID = pane.sessionID, let info = info(for: pane) else { return }
        pane.hibernating = true
        let hostID = pane.hostID ?? pane.hostStatus?.hostID
        let hostPID = pane.hostStatus?.pid
        let after = Self.hibernateMinutes * 60
        PCodeHostControlRPC.release(sessionID: sessionID, hostID: hostID) { [weak self, weak pane] ok in
            guard let self, let pane else { return }
            pane.hibernating = false
            guard ok else {
                // A host too old for `release`, or unreachable: try again a full period on.
                pane.lastShownAt = Date()
                return
            }
            // Still out of sight, still quiet, and still this session: nothing
            // changed while the request was out.
            let stillIdle = !self.restarting && pane.id != self.selected && pane.id != self.peek.target?.paneID
                && Date().timeIntervalSince(pane.lastShownAt) >= after
                && pane.shell == nil && pane.work?.isQuiet == true && pane.sessionID == sessionID
            guard stillIdle, let index = self.panes.firstIndex(where: { $0 === pane }) else {
                // Shown or busy again: take the release back, so the host neither
                // stops when this pane later lets go nor keeps its worktree then.
                PCodeHostControlRPC.release(sessionID: sessionID, hostID: hostID, cancel: true) { _ in }
                return
            }
            if let hostPID { self.releasing[sessionID] = hostPID }
            // Listed as dormant first, so the session is never briefly a detached host.
            self.dormant.append(info)
            self.peek.clearHover(paneID: pane.id)
            self.panes.remove(at: index)
            // As `close` lets go of a pane, but leaving its host to `release`.
            // Out of `panes` first: a terminal's close notification finds no pane.
            if let surface = pane.surface { PCode.retire(surface) }
            pane.detachAgentHandlers()
            pane.composer?.stop()
            self.saveOpen()
        }
    }

    /// Whether `view`'s command has exited: Ghostty saw it exit, or no process
    /// has its terminal as controlling terminal any more.
    @MainActor
    static func processGone(
        _ view: Ghostty.SurfaceView,
        ttyInUse: (String) -> Bool? = PCodeWorkspace.ttyInUse
    ) -> Bool {
        guard view.surface != nil else { return false }  // Already freed: closing.
        if view.processExited { return true }
        guard let tty = view.surfaceModel?.ttyName, !tty.isEmpty else { return false }
        return ttyInUse(tty) == false  // nil (could not tell): leave it to the notification.
    }

    /// Whether any process has the terminal at `path` as its controlling
    /// terminal; nil when that can't be read.
    static func ttyInUse(_ path: String) -> Bool? {
        let device = path.hasPrefix("/") ? path : "/dev/\(path)"
        var info = Darwin.stat()
        guard Darwin.lstat(device, &info) == 0, (info.st_mode & S_IFMT) == S_IFCHR else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_TTY, Int32(info.st_rdev)]
        var size = 0
        // Asked with no buffer, the kernel answers with room to spare.
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        return size >= MemoryLayout<kinfo_proc>.stride
    }

    private func syncDetachedHostStatuses() {
        let openIDs = openSessionIDs
        let detached = allHostStatuses.filter { !openIDs.contains($0.key) }
        if detached != detachedHostStatuses {
            detachedHostStatuses = detached
        }
    }

    private func handleHostStatusesUpdate(_ statuses: [String: PCodeHostStatus]) {
        let previous = allHostStatuses
        allHostStatuses = statuses
        for (id, host) in statuses where host.isWorking && previous[id]?.isWorking != true {
            reopenBoardTasks(sessionID: id)
        }
        let openIDs = openSessionIDs
        let prevDetached = previous.filter { !openIDs.contains($0.key) }
        let newDetached = statuses.filter { !openIDs.contains($0.key) }

        if newDetached != detachedHostStatuses {
            detachedHostStatuses = newDetached
        }

        // Open panes announce their own transitions. A first host snapshot (or a host
        // restart) is a baseline, never a newly completed turn.
        for (id, old) in prevDetached where old.waitingForUser {
            if newDetached[id]?.hostID != old.hostID || newDetached[id]?.waitingForUser != true {
                resolveAlerts(sessionID: id, kinds: ["approval"])
            }
        }
        for (id, host) in newDetached {
            guard let old = prevDetached[id], old.hostID == host.hostID else { continue }
            if !old.waitingForUser && host.waitingForUser {
                announceTransition(sessionID: id, title: host.title, kind: "approval")
            } else if !host.isWorking, old.isWorking || host.turns > old.turns,
                      hostReportsUnseen(host), host.outcome == "done" || host.isFailedOutcome {
                announceTransition(sessionID: id, title: host.title, kind: host.isFailedOutcome ? "failed" : "completed")
            }
        }

        // Persist unseen responses from detached hosts so the badge survives host idle-stop
        // and non-selected pane opens (`reopen()`).
        for (id, host) in newDetached where hostReportsUnseen(host) && !unseenIDs.contains(id) {
            unseenIDs.insert(id)
        }
        // A dormant row shows its host's state while one runs (still letting go
        // after hibernating, or a terminal attached to it elsewhere).
        let dormantIDs = dormant.map(\.id)
        for id in dormantIDs where statuses[id].map(hostReportsUnseen) == true && !unseenIDs.contains(id) {
            unseenIDs.insert(id)
        }
        // Reopened open panes (e.g. across app restart) also inherit a background host's unseen flag
        // unless the user is actively viewing that pane right now.
        for pane in panes {
            guard let id = pane.sessionID, let host = statuses[id],
                  hostReportsUnseen(host), !isViewed(pane) else { continue }
            markUnseen(pane)
        }
        // Starting a new turn clears any previous error acknowledgment and prior attention flag.
        // Require an observed idle -> working transition (`previous[id]?.isWorking == false`)
        // and a short grace window so a fast mid-turn `notify_user` arriving ahead of the poll
        // or a reconnect to an already-working host never wipes live attention.
        let now = Date()
        for (id, host) in statuses where host.isWorking {
            if acknowledgedFailures[id] != nil {
                acknowledgedFailures.removeValue(forKey: id)
            }
            if previous[id]?.isWorking == false,
               sessionAttention[id] != nil,
               now.timeIntervalSince(liveAttentionReceivedAt[id] ?? .distantPast) > 2.5
            {
                attentionGeneration &+= 1
                sessionAttention.removeValue(forKey: id)
            }
        }
        hostUnseenDismissed = PCodeUnread.pruneDismissedHosts(hostUnseenDismissed, liveStatuses: statuses)
        if dormantIDs.contains(where: { previous[$0] != statuses[$0] }) {
            objectWillChange.send()
        }
        syncActivityTracker()

        // Reload history when a newly-seen detached host isn't in history yet, a detached host
        // disappears (cleaning up zero-turn stopped hosts / refreshing finished metadata), or a
        // detached host finishes a turn.
        let appearedUnknown = newDetached.keys.contains { previous[$0] == nil && historyByID[$0] == nil }
        let disappeared = prevDetached.keys.contains { newDetached[$0] == nil && !openIDs.contains($0) }
        let turnFinished = newDetached.contains { id, host in
            guard let prev = prevDetached[id] else { return false }
            return host.turns != prev.turns
        }
        if appearedUnknown || disappeared || turnFinished {
            scheduleHistoryReload()
        }
    }

    deinit {
        reconcileTimer?.invalidate()
        stopSidebarMonitoring()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private var appearanceObserver: NSKeyValueObservation?

    /// Follow macOS light/dark: each surface needs the scheme set on it, as
    /// Ghostty's own windows do for their surface trees, for a
    /// `theme = light:…,dark:…` config to switch it (and for pcode in it to
    /// hear the change, as a mode 2031 report).
    func followAppearance() {
        appearanceObserver = NSApplication.shared.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.syncColorScheme() }
        }
    }

    func syncColorScheme() {
        for pane in panes { pane.surfaces.forEach(PCode.applyColorScheme) }
    }

    /// Posted by a surface whose `pcodeSession` changed.
    static let sessionChanged = Notification.Name("com.pcode.workspace.sessionChanged")

    var selectedPane: PCodeSessionPane? { panes.first { $0.id == selected } }

    // MARK: Window navigation

    @Published private var navigation = PCodeNavigationHistory()
    private var replayingNavigation = false
    private var navigationGeneration = 0

    @MainActor var navigationBackTitle: String? { navigation.next(.back, valid: canRestore)?.title }
    @MainActor var navigationForwardTitle: String? { navigation.next(.forward, valid: canRestore)?.title }
    @MainActor var canNavigateBack: Bool { navigationBackTitle != nil }
    @MainActor var canNavigateForward: Bool { navigationForwardTitle != nil }
    @MainActor func navigateBack() { navigate(.back) }
    @MainActor func navigateForward() { navigate(.forward) }

    @MainActor private func navigationLocation() -> PCodeNavigationLocation? {
        let pane = selectedPane
        let board = showingBoard ? effectiveBoardProjectPath : nil
        let conductor = showingConductor && !isConductorPoppedOut
            ? PCodeNavigationLocation.Conductor(profile: conductorProfileID, scope: conductorScope,
                                                project: conductorSelectedProjectPath) : nil
        guard pane != nil || board != nil || conductor != nil else { return nil }
        let inspector = pane.map { PCodeNavigationLocation.Inspector($0) }
        let title: String
        if conductor != nil {
            title = "Conductor"
        } else if let board {
            title = "Board · \((board as NSString).lastPathComponent)"
        } else if let inspector, inspector.open, inspector.tab == .files,
                  let file = inspector.mode == .source ? inspector.source : inspector.diff {
            title = (file as NSString).lastPathComponent
        } else {
            title = pane.map { displayTitle(for: $0) } ?? "Session"
        }
        return .init(paneID: pane?.id, sessionID: pane?.sessionID, board: board,
                     boardSearch: showingBoard ? boardSearch : "", conductor: conductor,
                     inspector: inspector, position: pane?.navigationPosition?(), title: title,
                     responder: window?.firstResponder as? NSView, alongsideID: alongsidePane?.id)
    }

    /// Called by explicit navigation commands, not by observers of selected or activeFilePath.
    private func leaveNavigationLocation() {
        guard !restoring, !replayingNavigation else { return }
        MainActor.assumeIsolated {
            navigationGeneration &+= 1
            navigation.leave(navigationLocation())
        }
    }

    @MainActor private func navigationPane(_ location: PCodeNavigationLocation) -> PCodeSessionPane? {
        panes.first { $0.id == location.paneID || (location.sessionID != nil && $0.sessionID == location.sessionID) }
    }

    @MainActor private func canRestore(_ location: PCodeNavigationLocation) -> Bool {
        if let board = location.board { return !board.isEmpty && PCodeTaskBoardVisibility.shared.enabled }
        if location.conductor != nil { return !isConductorPoppedOut }
        let pane = navigationPane(location)
        guard pane != nil || location.sessionID.map({ id in dormant.contains { $0.id == id } }) == true else {
            return false
        }
        if let inspector = location.inspector, inspector.open, inspector.tab == .files,
           inspector.mode == .source, let path = inspector.source,
           pane?.filesStore.openBuffers.contains(where: { $0.path == path && !$0.isMissingOnDisk }) != true {
            return FileManager.default.fileExists(atPath: path)
        }
        return true
    }

    @MainActor private func navigate(_ direction: PCodeNavigationHistory.Direction) {
        guard !replayingNavigation else { return }
        navigationGeneration &+= 1
        let generation = navigationGeneration
        guard let destination = navigation.next(direction, valid: canRestore) else { return }
        if navigationPane(destination) == nil, let id = destination.sessionID,
           let info = dormant.first(where: { $0.id == id }) {
            // Keep both stacks untouched until the host lets go. A newer navigation
            // or a closed destination must not resurrect the dormant pane.
            afterHostRelease(id) { [weak self] in
                guard let self, self.navigationGeneration == generation,
                      self.canRestore(destination),
                      self.dormant.contains(where: { $0.id == id }) || self.navigationPane(destination) != nil,
                      self.open(self.historyByID[id] ?? info, select: false) != nil else { return }
                self.commitNavigation(direction)
            }
            return
        }
        commitNavigation(direction)
    }

    @MainActor private func commitNavigation(_ direction: PCodeNavigationHistory.Direction) {
        replayingNavigation = true
        defer { replayingNavigation = false }
        // Restoring invokes ordinary workspace commands. Don't hold an inout access to
        // the published stacks while those commands notify observers.
        var history = navigation
        history.move(direction, from: navigationLocation()) { canRestore($0) && restoreNavigation($0) }
        navigation = history
    }

    @MainActor private func restoreNavigation(_ location: PCodeNavigationLocation) -> Bool {
        let pane = navigationPane(location)
        guard pane != nil || location.board != nil || location.conductor != nil else { return false }
        endSessionSearch()
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        if location.conductor == nil { dismissDockedConductorIfNeeded() }
        if let pane {
            if pane !== selectedPane || showingBoard || showingGlobalBrowser {
                select(pane)
            }
            pendingSplit = nil
            alongsideID = panes.first { $0.id == location.alongsideID && $0 !== pane }?.id
            location.inspector?.restore(in: pane)
        }
        if let board = location.board {
            openBoard(for: board)
            boardSearch = location.boardSearch
        } else {
            showingBoard = false
        }
        if let conductor = location.conductor {
            setConductorProfile(conductor.profile)
            conductorSelectedProjectPath = conductor.project
            setConductorScope(conductor.scope)
            showConductor()
        }
        let generation = navigationGeneration
        DispatchQueue.main.async { [weak self, weak pane] in
            guard let self, self.navigationGeneration == generation else { return }
            if let pane, self.selectedPane === pane, let position = location.position {
                pane.restoreNavigationPosition(position)
            }
            if let view = location.responder, let window = self.window, view.window === window,
               !view.isHiddenOrHasHiddenAncestor {
                window.makeFirstResponder(view)
            }
        }
        return true
    }

    // MARK: Global browser & session transfer

    /// True when the Browser is mounted full-width inside the main workspace window.
    var isGlobalBrowserFullWidth: Bool {
        showingGlobalBrowser && !isGlobalBrowserPoppedOut
    }

    /// The popped-out Browser window has the keyboard.
    @MainActor
    var isPoppedOutBrowserKey: Bool {
        isGlobalBrowserPoppedOut && globalBrowserWindowController?.window?.isKeyWindow == true
    }

    /// Detached workspace-level browser store (`projectPath: nil`, no agent attached).
    /// Outlives individual sessions and can be viewed full-width or popped out into its own window.
    @MainActor
    var globalBrowserStore: PCodeInspectorBrowserStore {
        if let existing = _globalBrowserStore {
            return existing
        }
        let store = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false)
        _globalBrowserStore = store
        return store
    }

    /// Every store whose tabs the user can share with the browser assistant.
    @MainActor
    var assistantBrowserStores: [PCodeInspectorBrowserStore] {
        panes.map(\.browserStore) + [_globalBrowserStore].compactMap { $0 }
    }

    /// Opens the browser assistant aimed at `tabIDs` (empty: the tab current at Send), with
    /// an optional page selection and a prefilled prompt. Tabs are captured only at Send.
    @MainActor
    func askBrowserAgent(tabIDs: [UUID], selection: String? = nil, prompt: String = "") {
        // The panel lives beside the Browser: bring it (and the tab asked about) forward,
        // also when asked from a session's inspector browser.
        if let first = tabIDs.first, browserRegistry.entries.contains(where: { $0.id == first }) {
            showBrowserTab(first)
        } else if !showingGlobalBrowser || isGlobalBrowserPoppedOut {
            openGlobalBrowser()
        }
        browserAssistant.ask(tabIDs: tabIDs, selection: selection, prompt: prompt)
    }

    @MainActor
    func toggleGlobalBrowser() {
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        if isGlobalBrowserPoppedOut, let controller = globalBrowserWindowController {
            if controller.window?.isKeyWindow == true {
                controller.window?.performClose(nil)
            } else {
                controller.present()
            }
            return
        }
        if showingGlobalBrowser {
            dismissGlobalBrowser()
        } else {
            openGlobalBrowser()
        }
    }

    /// Opt-in "Follow active session" for the detached Browser. Passive following should
    /// neither raise the window nor create empty tabs.
    @MainActor
    func revealBrowserSession(_ id: UUID) {
        guard displayedBrowserStore.canAutomaticallySwitchTabs else { return }
        if let entry = browserRegistry.mostRecentTab(sessionID: id), entry.canAutomaticallySelect {
            browserFocusStore = entry.store
            entry.store.selectTab(entry.id)
            browserRegistry.touch(entry.id)
        }
    }

    @MainActor
    func openGlobalBrowser() {
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        if isGlobalBrowserPoppedOut, let controller = globalBrowserWindowController {
            controller.present()
            return
        }
        showingBoard = false
        if displayedBrowserStore.activeTab.isPlaceholder, displayedBrowserStore.canAutomaticallySwitchTabs {
            if let last = browserRegistry.entries.first(where: { $0.canAutomaticallySelect }) {
                browserFocusStore = last.store
                last.store.selectTab(last.id)
            } else if globalBrowserStore.canAutomaticallySwitchTabs {
                browserFocusStore = nil
                let profile = globalBrowserStore.profileForNewTab(emptySpaceProfileID)
                if globalBrowserStore.activeTab.historyProfileID != profile.id {
                    globalBrowserStore.newTab(profileID: profile.id)
                }
            }
        }
        showingGlobalBrowser = true
        window?.makeKeyAndOrderFront(nil)
    }

    @MainActor
    func updateGlobalBrowserSplit(tabIDs: Set<UUID>, owner: UUID) {
        var next = globalBrowserSplitState
        next.update(tabIDs: tabIDs, owner: owner) { [self] id in
            browserSplitTab(id)?.store.storeID
        }
        if next != globalBrowserSplitState {
            globalBrowserSplitState = next
        }
    }

    @MainActor
    func clearGlobalBrowserSplit(owner: UUID? = nil) {
        var next = globalBrowserSplitState
        next.clear(owner: owner)
        if next != globalBrowserSplitState {
            globalBrowserSplitState = next
        }
    }

    @MainActor
    func isPoppedOutBrowserDisplaying(store: PCodeInspectorBrowserStore) -> Bool {
        globalBrowserSplitState.isPoppedOutDisplaying(
            store: store,
            isPoppedOut: isGlobalBrowserPoppedOut,
            displayedStore: displayedBrowserStore
        )
    }

    @MainActor
    func isPoppedOutBrowserDisplaying(tabID: UUID) -> Bool {
        globalBrowserSplitState.isPoppedOutDisplaying(
            tabID: tabID,
            isPoppedOut: isGlobalBrowserPoppedOut,
            displayedStore: displayedBrowserStore
        )
    }

    @MainActor
    func dismissGlobalBrowser() {
        guard showingGlobalBrowser else { return }
        clearGlobalBrowserSplit()
        showingGlobalBrowser = false
        if let pane = selectedPane {
            DispatchQueue.main.async { [weak pane] in
                pane?.focusInput()
            }
        } else {
            launcherFocusTrigger += 1
        }
    }

    @MainActor
    func popOutGlobalBrowser() {
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        clearGlobalBrowserSplit()
        let store = displayedBrowserStore
        // Unmount from the main window before mounting in the pop-out window so `WKWebView`
        // never fights over two superviews.
        showingGlobalBrowser = false
        isGlobalBrowserPoppedOut = true
        if let existing = globalBrowserWindowController {
            existing.present()
            return
        }
        let controller = PCodeGlobalBrowserWindowController(
            workspace: self,
            store: store,
            ghostty: ghostty
        ) { [weak self] in
            MainActor.assumeIsolated {
                self?.globalBrowserWindowDidClose()
            }
        }
        globalBrowserWindowController = controller
        controller.present()
    }

    @MainActor
    func dockGlobalBrowser() {
        if let controller = globalBrowserWindowController {
            globalBrowserWindowController = nil
            controller.closeProgrammatically()
        }
        clearGlobalBrowserSplit()
        if browserPalette?.poppedOut == true { browserPalette = nil }
        isGlobalBrowserPoppedOut = false
        showingBoard = false
        showingDirectoryPicker = false
        showingGlobalBrowser = true
        window?.makeKeyAndOrderFront(nil)
    }

    @MainActor
    private func globalBrowserWindowDidClose() {
        globalBrowserWindowController = nil
        clearGlobalBrowserSplit()
        if browserPalette?.poppedOut == true { browserPalette = nil }
        isGlobalBrowserPoppedOut = false
    }

    @MainActor
    func teardownGlobalBrowser() {
        if let controller = globalBrowserWindowController {
            globalBrowserWindowController = nil
            controller.closeProgrammatically()
        }
        clearGlobalBrowserSplit()
        browserPalette = nil
        isGlobalBrowserPoppedOut = false
        showingGlobalBrowser = false
        _globalBrowserStore?.teardown()
        _globalBrowserStore = nil
    }

    // MARK: Global Conductor

    /// Active profile ID for Conductor, falling back to Default if the saved profile no longer exists.
    @MainActor
    func effectiveConductorProfileID(profileStore: PCodeProfileStore = .shared) -> UUID {
        profileStore.profile(id: conductorProfileID)?.id ?? PCodeProfile.defaultID
    }

    /// Sidebar project groups belonging to Conductor's active profile.
    @MainActor
    func conductorProjectGroups(profileStore: PCodeProfileStore = .shared) -> [PCodeProjectGroup] {
        PCodeConductor.filterProjects(
            projectGroups,
            forProfile: conductorProfileID,
            profileStore: profileStore
        )
    }

    /// Sidebar project groups belonging to Conductor's active profile (using the shared profile store).
    @MainActor
    var conductorProjectGroups: [PCodeProjectGroup] {
        conductorProjectGroups(profileStore: .shared)
    }

    /// Normalized path of the active project for Conductor within its selected profile, if any.
    @MainActor
    func conductorFocusedProjectPath(profileStore: PCodeProfileStore = .shared) -> String? {
        conductorFocusedProjectPath(in: conductorProjectGroups(profileStore: profileStore))
    }

    /// `conductorFocusedProjectPath` among already-built Conductor project `groups`.
    @MainActor
    private func conductorFocusedProjectPath(in groups: [PCodeProjectGroup]) -> String? {
        PCodeConductor.resolveFocusedProject(
            eligible: groups,
            explicitPath: conductorSelectedProjectPath,
            selectedPanePath: selectedPane.map { projectPath(for: $0) },
            boardPath: showingBoard ? effectiveBoardProjectPath : nil
        )
    }

    /// Normalized path of the currently focused project in Conductor's active profile, if any.
    @MainActor
    var conductorFocusedProjectPath: String? {
        conductorFocusedProjectPath(profileStore: .shared)
    }

    /// Display name of the currently focused project in Conductor's active profile, if any.
    @MainActor
    func conductorFocusedProjectName(profileStore: PCodeProfileStore = .shared) -> String? {
        let groups = conductorProjectGroups(profileStore: profileStore)
        return Self.conductorProjectName(path: conductorFocusedProjectPath(in: groups), in: groups)
    }

    /// Display name for a Conductor project `path`: its group's name, else `~` or its last component.
    static func conductorProjectName(path: String?, in groups: [PCodeProjectGroup]) -> String? {
        guard let path, !path.isEmpty else { return nil }
        if let group = groups.first(where: { $0.path == path }) {
            return group.name
        }
        if path == normalizePath(NSHomeDirectory()) { return "~" }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    /// Conductor's projects, focused project and scoped fleet counts from a single
    /// `conductorProjectGroups` build, for views that would otherwise build it repeatedly.
    @MainActor
    func conductorScopeSnapshot(profileStore: PCodeProfileStore = .shared) -> PCodeConductorScopeSnapshot {
        let groups = conductorProjectGroups(profileStore: profileStore)
        let path = conductorFocusedProjectPath(in: groups)
        let isProjectScope = conductorScope == .currentProject
        return PCodeConductorScopeSnapshot(
            projects: groups,
            focusedProjectPath: path,
            focusedProjectName: Self.conductorProjectName(path: path, in: groups),
            isProjectScope: isProjectScope,
            fleet: .capture(from: self, groups: groups, projectPath: isProjectScope ? path : nil)
        )
    }

    /// Display name of the currently focused project in Conductor's active profile, if any.
    @MainActor
    var conductorFocusedProjectName: String? {
        conductorFocusedProjectName(profileStore: .shared)
    }

    var isConductorRunning: Bool {
        conductorPane?.activity == .running || conductorPane?.composer?.isBusy == true
    }

    func unreadCount(in group: PCodeProjectGroup) -> Int {
        group.unreadCount(unseenIDs)
    }

    func setConductorScope(_ scope: PCodeConductorScope) {
        if scope == .all {
            conductorSelectedProjectPath = nil
        }
        conductorScope = scope
        PCodeConductor.saveScope(scope)
    }

    /// Scope Conductor to a specific project path, or `nil` for all projects in the active profile.
    @MainActor
    func selectConductorProject(_ path: String?, recordHistory: Bool = true) {
        if recordHistory, showingConductor,
           path.map(Self.normalizePath) != conductorSelectedProjectPath || (path == nil && conductorScope != .all) {
            leaveNavigationLocation()
        }
        if let raw = path, !raw.isEmpty {
            conductorSelectedProjectPath = Self.normalizePath(raw)
            setConductorScope(.currentProject)
        } else {
            conductorSelectedProjectPath = nil
            setConductorScope(.all)
        }
    }

    /// Normalized path of the project currently displayed in the main window (the open Board's
    /// project when visible, otherwise the selected session pane's project).
    var activeWindowProjectPath: String? {
        PCodeConductor.resolveActiveWindowProject(
            showingBoard: showingBoard,
            boardPath: showingBoard ? effectiveBoardProjectPath : nil,
            selectedPanePath: selectedPane.map { projectPath(for: $0) }
        )
    }

    /// Open Conductor pre-scoped to `projectPath` and its resolved account profile.
    @MainActor
    func openConductor(forProject projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        guard !normalized.isEmpty else {
            showConductor(followActiveProject: true)
            return
        }
        PCodeProfileStore.shared.reload()
        let targetProfileID = PCodeProfileStore.shared.profile(forProject: normalized).id
        let switching = targetProfileID != conductorProfileID
        if switching { setConductorProfile(targetProfileID, recordHistory: true) }
        selectConductorProject(normalized, recordHistory: !switching)
        showConductor()
    }

    @MainActor
    func setConductorProfile(_ profileID: UUID, recordHistory: Bool = false) {
        let resolved = PCodeProfileStore.shared.profile(id: profileID)?.id ?? PCodeProfile.defaultID
        guard resolved != conductorProfileID else { return }
        if recordHistory && showingConductor { leaveNavigationLocation() }
        conductorProfileID = resolved
        PCodeConductor.saveProfileID(resolved)
        conductorSelectedProjectPath = nil
        let nextScope = PCodeConductor.resolveScopeAfterProfileSwitch(
            currentScope: conductorScope,
            activeWindowProjectPath: activeWindowProjectPath,
            targetProfileID: resolved,
            config: PCodeProfileStore.shared.config
        )
        if nextScope != conductorScope {
            setConductorScope(nextScope)
        }
        conductorProfileSwitchGeneration &+= 1
        let generation = conductorProfileSwitchGeneration
        conductorPendingStopSessionID = nil

        let hadPaneOrVisible = conductorPane != nil || showingConductor || isConductorPoppedOut
        if let existing = conductorPane {
            let oldHostID = existing.hostID ?? existing.launchHostID
            let oldSessionID = existing.sessionID
            existing.composer?.stop()
            conductorCancellable = nil
            conductorPane = nil

            if let oldSessionID, !oldSessionID.isEmpty {
                conductorStoppingSessionIDs.insert(oldSessionID)
            }
            if oldHostID != nil || oldSessionID != nil {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let pids = Self.stopHost(hostID: oldHostID, sessionID: oldSessionID)
                    let deadline = Date().addingTimeInterval(5)
                    while Date() < deadline, pids.contains(where: { kill($0, 0) == 0 }) {
                        usleep(50_000)
                    }
                    guard let oldSessionID, !oldSessionID.isEmpty else { return }
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.conductorStoppingSessionIDs.remove(oldSessionID)
                        let waiters = self.conductorStopWaiters.removeValue(forKey: oldSessionID) ?? []
                        for waiter in waiters { waiter() }
                    }
                }
            }
        }
        guard hadPaneOrVisible else { return }

        let activateFreshPane: () -> Void = { [weak self] in
            guard let self, self.conductorProfileSwitchGeneration == generation else { return }
            self.conductorPendingStopSessionID = nil
            let fresh = self.ensureConductorPane(attachExistingHost: false)
            if self.showingConductor || self.isConductorPoppedOut {
                DispatchQueue.main.async { [weak fresh] in
                    fresh?.composer?.focus()
                }
            }
        }

        // Only wait for a background stop if we're switching right back to a session currently stopping.
        if let nextSaved = PCodeConductor.loadSessionID(forProfile: resolved),
           conductorStoppingSessionIDs.contains(nextSaved)
        {
            conductorPendingStopSessionID = nextSaved
            conductorStopWaiters[nextSaved, default: []].append(activateFreshPane)
        } else {
            activateFreshPane()
        }
    }

    /// Lazily create and start the persistent global Conductor pane.
    @MainActor
    @discardableResult
    func ensureConductorPane(attachExistingHost: Bool = true) -> PCodeSessionPane {
        if let existing = conductorPane { return existing }
        let profileID = effectiveConductorProfileID()
        let directory = PCodeConductor.ensureDirectoryExists(profileID: profileID)
        var savedSessionID = PCodeConductor.loadSessionID(forProfile: profileID)
        if let sid = savedSessionID {
            let sessionDir = PCodeSessionInfo.root.appendingPathComponent(sid, isDirectory: true)
            let infoURL = sessionDir.appendingPathComponent("session.json", isDirectory: false)
            var validForProfile = FileManager.default.fileExists(atPath: sessionDir.path)
            if validForProfile,
               let data = try? Data(contentsOf: infoURL),
               let info = try? JSONDecoder().decode(PCodeSessionInfo.self, from: data)
            {
                validForProfile = PCodeProfilesConfig.normalizedPath(info.workspace)
                    == PCodeProfilesConfig.normalizedPath(directory)
            }
            if !validForProfile {
                savedSessionID = nil
                PCodeConductor.saveSessionID(nil, forProfile: profileID)
            }
        }
        let existingHostID = attachExistingHost
            ? savedSessionID.flatMap { sid in
                PCodeSessionInfo.liveHostTarget(forSessionID: sid)?.hostID
            }
            : nil
        let launchHostID = existingHostID ?? Self.newHostID()
        let seed = PCodeConductor.makeSeed(profileID: profileID)
        let session = PCodeComposerSession(
            directory: directory,
            resumeSessionID: savedSessionID,
            launchHostID: launchHostID,
            existingHostID: existingHostID,
            projectPath: nil,
            seed: seed,
            isConductor: true,
            conductorProfileID: profileID
        )
        let pane = PCodeSessionPane(
            composer: session,
            directory: directory,
            projectPath: nil,
            sessionID: savedSessionID,
            restoringHost: existingHostID != nil
        )
        pane.launchHostID = launchHostID
        session.onSessionReported = { [weak pane] sessionID, hostID in
            if let hostID, !hostID.isEmpty {
                pane?.hostID = hostID
                pane?.lastHostID = hostID
            }
            if let sessionID, !sessionID.isEmpty {
                pane?.sessionID = sessionID
                PCodeConductor.saveSessionID(sessionID, forProfile: profileID)
            }
        }
        session.onConversationReset = { [weak pane, weak session] in
            PCodeConductor.saveSessionID(nil, forProfile: profileID)
            if let pane, let session, !session.hasSentInput {
                pane.resetToBlank()
            } else {
                pane?.sessionID = nil
            }
        }
        session.onCloseRequested = { [weak self] in
            Task { @MainActor [weak self] in
                self?.dismissConductor()
            }
        }
        // The docked card stays mounted off-screen while hidden; hold focus requests until
        // it is showing (or popped out) rather than focusing an invisible composer.
        session.canTakeFocus = { [weak self] in
            guard let self else { return false }
            return MainActor.assumeIsolated { self.showingConductor || self.isConductorPoppedOut }
        }
        session.onEscape = { [weak self] in
            guard let self else { return false }
            return MainActor.assumeIsolated {
                guard self.canDismissConductorOnEscape(
                    in: self.window,
                    isOverlay: self.isConductorSplitOverlay,
                    requireConductorFocus: false
                ) else { return false }
                self.dismissConductor()
                return true
            }
        }
        session.conductorContextProvider = { [weak self] in
            guard let self else { return [:] }
            return MainActor.assumeIsolated {
                PCodeConductorWorkspaceRPC.contextPayload(for: self)
            }
        }
        session.onWorkspaceAction = { [weak self, weak session] action, params, completion in
            DispatchQueue.main.async { [weak self, weak session] in
                guard let self else {
                    completion(["ok": false, "error": "Pcode.app workspace is no longer available."])
                    return
                }
                guard let session, self.conductorPane?.composer === session else {
                    completion(["ok": false, "error": "Conductor switched profiles; action ignored."])
                    return
                }
                let result = PCodeConductorWorkspaceRPC.handle(
                    action: action,
                    params: params,
                    workspace: self
                )
                completion(result)
            }
        }
        pane.onActivityChange = { [weak self] in
            self?.syncKeepAwake()
        }
        conductorCancellable = Publishers.Merge(
            pane.objectWillChange,
            session.objectWillChange
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        conductorPane = pane
        session.start()
        return pane
    }

    @MainActor
    func toggleConductor() {
        if isConductorPoppedOut, let controller = conductorWindowController {
            if controller.window?.isKeyWindow == true {
                controller.window?.performClose(nil)
            } else {
                controller.present()
            }
            return
        }
        if showingConductor {
            dismissConductor()
        } else {
            showConductor(followActiveProject: true)
        }
    }

    @MainActor
    func showConductor(followActiveProject: Bool = false) {
        if isConductorPoppedOut, let controller = conductorWindowController {
            controller.present()
            return
        }
        if !showingConductor {
            leaveNavigationLocation()
            conductorPreviousResponder = window?.firstResponder
        }
        PCodeProfileStore.shared.reload()
        if followActiveProject {
            let target = PCodeConductor.resolveGlobalOpenTarget(
                currentProfileID: conductorProfileID,
                activeWindowProjectPath: activeWindowProjectPath,
                isConductorRunning: isConductorRunning,
                config: PCodeProfileStore.shared.config
            )
            if target.profileID != conductorProfileID {
                setConductorProfile(target.profileID)
            }
            if target.scopeToAllProjects {
                setConductorScope(.all)
            }
        } else if PCodeProfileStore.shared.profile(id: conductorProfileID) == nil {
            setConductorProfile(PCodeProfile.defaultID)
        }
        peek.dismiss(restoreFocus: false)
        // Docked Conductor takes the right edge the `/btw` side card uses (Ctrl+Q reopens it).
        if let composer = selectedPane?.composer, composer.btwDrawer.isOpen {
            composer.closeBtw()
        }
        showingConductor = true
        // Never attach to or race a Conductor host for this profile that is still stopping in the background
        // (e.g. when `setConductorProfile` returned early because `conductorPane` was nil while hidden).
        if conductorPendingStopSessionID == nil,
           conductorPane == nil,
           let nextSaved = PCodeConductor.loadSessionID(forProfile: effectiveConductorProfileID()),
           conductorStoppingSessionIDs.contains(nextSaved)
        {
            conductorProfileSwitchGeneration &+= 1
            let generation = conductorProfileSwitchGeneration
            conductorPendingStopSessionID = nextSaved
            conductorStopWaiters[nextSaved, default: []].append { [weak self] in
                guard let self, self.conductorProfileSwitchGeneration == generation else { return }
                self.conductorPendingStopSessionID = nil
                guard self.showingConductor || self.isConductorPoppedOut else { return }
                let fresh = self.ensureConductorPane(attachExistingHost: false)
                DispatchQueue.main.async { [weak fresh] in
                    fresh?.composer?.focus()
                }
            }
            return
        }
        guard conductorPendingStopSessionID == nil else { return }
        let pane = ensureConductorPane()
        DispatchQueue.main.async { [weak pane] in
            pane?.composer?.focus()
        }
    }

    /// Run `body` while suppressing `select(_:)` auto-focus when `condition` is true.
    func withSelectFocusSuppressed<T>(when condition: Bool, _ body: () -> T) -> T {
        guard condition else { return body() }
        let previous = suppressNextSelectFocus
        suppressNextSelectFocus = true
        defer { suppressNextSelectFocus = previous }
        return body()
    }

    /// True while Conductor is visible as a floating overlay covering the main pane (narrow window).
    var isConductorSplitOverlay: Bool {
        showingConductor && !isConductorPoppedOut
            && detailSize.width > 0
            && PCodeConductorLayout.shouldUseOverlay(totalWidth: detailSize.width)
    }

    /// True while keyboard focus is inside the docked Conductor card (composer, transcript,
    /// or any header/empty-state control focused via Full Keyboard Access).
    var isConductorFocused: Bool {
        guard showingConductor, !isConductorPoppedOut,
              let pane = conductorPane,
              let responder = window?.firstResponder
        else { return false }
        if pane.ownsFocus(responder) { return true }
        if let view = responder as? NSView,
           let cardView = conductorCardBoundsView,
           view.window === cardView.window,
           !view.isHiddenOrHasHiddenAncestor,
           selectedPane?.ownsFocus(view) != true
        {
            let cardFrame = cardView.convert(cardView.bounds, to: nil)
            let viewFrame = view.convert(view.bounds, to: nil)
            let center = NSPoint(x: viewFrame.midX, y: viewFrame.midY)
            return cardFrame.contains(center)
        }
        return false
    }

    /// True when pressing Escape in `window` should dismiss docked Conductor.
    ///
    /// In side-by-side split mode, Escape only dismisses Conductor when focus is inside
    /// Conductor (so pressing Escape in the active session on the left never closes it).
    /// In narrow overlay mode, Escape closes Conductor regardless of focus.
    @MainActor
    func canDismissConductorOnEscape(
        in window: NSWindow?,
        isOverlay: Bool,
        requireConductorFocus: Bool = true
    ) -> Bool {
        let hasMarkedText = (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
        let hasAttachedSheetOrChildWindow = window.map {
            $0.attachedSheet != nil || ($0.childWindows?.contains(where: { $0.isVisible }) == true)
        } ?? false
        let hasKeyboardPickerOrOverlay = window.map {
            PCode.keyboardPicker(in: $0) != nil || PCode.keyboardOverlay(in: $0) != nil
        } ?? false
        let hasBlockingWorkspaceOverlay = showingDirectoryPicker
            || showingQuickAddTask
            || editingTask != nil
            || peek.isShowing
            || (sessionSearchActive && sessionSearch.fieldFocused)
            || hasKeyboardPickerOrOverlay
        let hasActiveConductorPopoverOrMenu = conductorPane?.composer?.hasActivePopoverOrMenu == true
        let hasFindBarOrTranscriptSelection: Bool = {
            guard let scroll = conductorPane?.transcriptScrollView else { return false }
            if scroll.isFindBarVisible { return true }
            let doc = scroll.transcriptDocumentView
            return window?.firstResponder === doc && doc.selection != nil
        }()
        return PCodeConductorEscapePolicy.shouldDismiss(
            showingConductor: showingConductor,
            isPoppedOut: isConductorPoppedOut,
            isOverlay: isOverlay,
            requireConductorFocus: requireConductorFocus,
            isConductorFocused: isConductorFocused,
            hasMarkedText: hasMarkedText,
            hasAttachedSheetOrChildWindow: hasAttachedSheetOrChildWindow,
            hasBlockingWorkspaceOverlay: hasBlockingWorkspaceOverlay,
            hasActiveConductorPopoverOrMenu: hasActiveConductorPopoverOrMenu,
            hasFindBarOrTranscriptSelection: hasFindBarOrTranscriptSelection
        )
    }

    @MainActor
    func dismissConductor(recordHistory: Bool = true) {
        guard showingConductor else { return }
        if recordHistory { leaveNavigationLocation() }
        let wasConductorFocused = isConductorFocused
        let conductorResponder = wasConductorFocused ? window?.firstResponder : nil
        showingConductor = false
        let previous = conductorPreviousResponder
        conductorPreviousResponder = nil
        // If focus is already live outside Conductor (e.g. user pressed ⌥⌘K while working
        // in the active session beside Conductor), keep their current responder intact.
        if !wasConductorFocused,
           let responder = window?.firstResponder as? NSView,
           !responder.isHiddenOrHasHiddenAncestor,
           conductorPane?.ownsFocus(responder) != true
        {
            return
        }
        let showingSessionPane = !showingBoard && !isGlobalBrowserFullWidth
        if let previous,
           let window,
           let prevView = previous as? NSView,
           prevView.window === window,
           !prevView.isHiddenOrHasHiddenAncestor,
           (!showingSessionPane || selectedPane == nil || selectedPane?.ownsFocus(prevView) == true),
           previous !== window.firstResponder,
           window.makeFirstResponder(previous)
        {
            return
        }
        if showingSessionPane {
            selectedPane?.focusInput()
        }
        // The docked card stays mounted off-screen while hidden, so never leave typing
        // going into its invisible composer.
        if let window, let responder = window.firstResponder,
           responder === conductorResponder || conductorPane?.ownsFocus(responder) == true
        {
            window.makeFirstResponder(nil)
        }
    }

    /// `PCodeConductorBtwPolicy`: whether `pane`'s `/btw` side card may open now.
    @MainActor
    func btwWillOpen(in pane: PCodeSessionPane, explicit: Bool) -> Bool {
        let paneVisible = !showingBoard && !isGlobalBrowserFullWidth && selectedPane === pane
        switch PCodeConductorBtwPolicy.decision(
            conductorDocked: showingConductor && !isConductorPoppedOut,
            paneVisible: paneVisible,
            explicit: explicit
        ) {
        case .open:
            return true
        case .dismissConductorThenOpen:
            dismissConductor()
            return true
        case .skip:
            return false
        }
    }

    @MainActor
    func dismissDockedConductorIfNeeded() {
        if showingConductor && !isConductorPoppedOut {
            dismissConductor(recordHistory: false)
        }
    }

    @MainActor
    func popOutConductor() {
        _ = ensureConductorPane()
        showingConductor = false
        conductorPreviousResponder = nil
        isConductorPoppedOut = true
        if let existing = conductorWindowController {
            existing.present()
            return
        }
        let controller = PCodeConductorWindowController(
            workspace: self,
            ghostty: ghostty
        ) { [weak self] in
            MainActor.assumeIsolated {
                self?.conductorWindowDidClose()
            }
        }
        conductorWindowController = controller
        controller.present()
    }

    @MainActor
    func dockConductor() {
        if let controller = conductorWindowController {
            conductorWindowController = nil
            controller.closeProgrammatically()
        }
        isConductorPoppedOut = false
        showConductor()
    }

    @MainActor
    private func conductorWindowDidClose() {
        conductorWindowController = nil
        isConductorPoppedOut = false
    }

    @MainActor
    func newConductorConversation(prompt: String? = nil) {
        let trimmed = prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextPrompt = (trimmed?.isEmpty == false) ? trimmed : nil
        let profileID = effectiveConductorProfileID()
        if let existing = conductorPane, let composer = existing.composer {
            // Check `.failed` before `isBusy` so a failed host with a queued outbox can still recover.
            if case .failed = composer.connection {
                let oldHostID = existing.hostID ?? existing.launchHostID
                let oldSessionID = existing.sessionID
                composer.stop()
                conductorCancellable = nil
                conductorPane = nil
                PCodeConductor.saveSessionID(nil, forProfile: profileID)
                if oldHostID != nil || oldSessionID != nil {
                    DispatchQueue.global(qos: .utility).async {
                        _ = Self.stopHost(hostID: oldHostID, sessionID: oldSessionID)
                    }
                }
                let fresh = ensureConductorPane(attachExistingHost: false)
                if let nextPrompt {
                    _ = fresh.composer?.submitPrompt(nextPrompt)
                }
                DispatchQueue.main.async { [weak fresh] in
                    fresh?.composer?.focus()
                }
                return
            }
            if composer.isBusy {
                composer.showToast("Wait for Conductor to finish or press Ctrl+C before starting a new conversation.")
                return
            }
            if nextPrompt != nil, !composer.state.startupError.isEmpty {
                composer.showToast("Fix the startup error before starting a new conversation.")
                return
            }
            if let nextPrompt {
                composer.resetConversationAndSubmit(nextPrompt)
            } else {
                composer.sendSessionCommand("/new")
            }
            composer.focus()
            return
        }
        PCodeConductor.saveSessionID(nil, forProfile: profileID)
        let fresh = ensureConductorPane()
        if let nextPrompt {
            _ = fresh.composer?.submitPrompt(nextPrompt)
        }
    }

    @MainActor
    func submitConductorPrompt(_ prompt: String, forProject projectPath: String? = nil) {
        if let projectPath, !projectPath.isEmpty {
            openConductor(forProject: projectPath)
        } else if !showingConductor && !isConductorPoppedOut {
            showConductor()
        }
        if let pendingID = conductorPendingStopSessionID {
            let generation = conductorProfileSwitchGeneration
            conductorStopWaiters[pendingID, default: []].append { [weak self] in
                guard let self, self.conductorProfileSwitchGeneration == generation,
                      let pane = self.conductorPane
                else { return }
                _ = pane.composer?.submitPrompt(prompt)
                pane.composer?.focus()
            }
            return
        }
        let pane = ensureConductorPane()
        _ = pane.composer?.submitPrompt(prompt)
        pane.composer?.focus()
    }

    /// Ask Conductor to inspect Inbox sessions and report which are actually done vs need attention.
    @MainActor
    func summarizeInbox(projectName: String? = nil, projectPath: String? = nil) {
        submitConductorPrompt(
            PCodeConductor.summarizeInboxPrompt(projectName: projectName),
            forProject: projectPath
        )
    }

    // MARK: Session Attention & Notifications (`notify_user`)

    private func showTraffic(_ event: PCodeSessionTraffic) {
        let cues = event.cues(now: Date())
        guard let expires = cues.values.first?.expires else { return }
        trafficCues.merge(cues) { old, new in old.expires > new.expires ? old : new }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, expires.timeIntervalSinceNow)) { [weak self] in
            guard let self else { return }
            // A newer exchange may have reused either endpoint.
            self.trafficCues = self.trafficCues.filter { $0.value.expires > expires }
        }
    }

    private func resolveAlerts(sessionID: String, kinds: Set<String>) {
        MainActor.assumeIsolated {
            for event in notificationWatcher.history where event.sessionID == sessionID && kinds.contains(event.kind)
                && !notificationWatcher.resolvedIDs.contains(event.id) {
                notificationWatcher.resolve(sessionID: sessionID, id: event.id)
            }
        }
    }

    private func announceTransition(sessionID: String, title: String, kind: String) {
        guard !sessionID.isEmpty, notificationWatcher.isViewingSession?(sessionID) != true,
              sessionAttention[sessionID] == nil,
              Date().timeIntervalSince(liveAttentionReceivedAt[sessionID] ?? .distantPast) > 2.5,
              // The host writes attention.json before the watcher sees the explicit request.
              PCodeSessionAttention.load(sessionID: sessionID) == nil else { return }
        let message: String
        switch kind {
        case "approval": message = "Waiting for your input."
        case "failed": message = "The turn failed."
        default: message = "The turn finished."
        }
        let event = PCodeSessionAttention(
            id: UUID().uuidString, sessionID: sessionID, kind: kind, message: message,
            workspace: historyByID[sessionID]?.workspace ?? "", title: title,
            createdAt: ISO8601DateFormatter().string(from: Date()))
        MainActor.assumeIsolated { notificationWatcher.deliver(event) }
    }

    func attention(for sessionID: String?) -> PCodeSessionAttention? {
        guard let sessionID, !sessionID.isEmpty else { return nil }
        return sessionAttention[sessionID]
    }

    @MainActor
    func handleNotificationEvent(_ event: PCodeSessionAttention) {
        guard !event.sessionID.isEmpty else { return }
        if event.kind == "info" { liveAttentionReceivedAt[event.sessionID] = Date() }
        if event.isPersistentAttention {
            attentionGeneration &+= 1
            dismissedAttentionIDs.removeValue(forKey: event.sessionID)
            liveAttentionReceivedAt[event.sessionID] = Date()
            if sessionAttention[event.sessionID] != event {
                sessionAttention[event.sessionID] = event
            }
        }
    }

    @MainActor
    func dismissAttention(for sessionID: String) {
        guard !sessionID.isEmpty else { return }
        attentionGeneration &+= 1
        if let existing = sessionAttention.removeValue(forKey: sessionID), !existing.id.isEmpty {
            dismissedAttentionIDs[sessionID] = existing.id
        }
        liveAttentionReceivedAt.removeValue(forKey: sessionID)
        // Single local unlink; deleting synchronously avoids racing an overlapping reloadHistory.
        if let dismissed = dismissedAttentionIDs[sessionID],
           PCodeSessionAttention.load(sessionID: sessionID)?.id == dismissed {
            _ = PCodeSessionAttention.clear(sessionID: sessionID)
        }
    }

    @MainActor
    @discardableResult
    func openSessionFromNotification(
        sessionID: String,
        workspacePath: String = "",
        allowWorkspaceFallback: Bool = true
    ) -> PCodeSessionPane? {
        defer { if isConductorSplitOverlay { dismissConductor(recordHistory: false) } }
        if isGlobalBrowserFullWidth { dismissGlobalBrowser() }
        guard !sessionID.isEmpty else { return allowWorkspaceFallback ? selectedPane : nil }
        if let pane = panes.first(where: { $0.sessionID == sessionID }) {
            select(pane)
            return pane
        }
        if let info = notificationInfo(sessionID: sessionID) { return open(info, select: true) }
        if allowWorkspaceFallback, !workspacePath.isEmpty {
            let norm = Self.normalizePath(workspacePath)
            if let pane = panes.first(where: { self.projectPath(for: $0) == norm }) {
                select(pane)
                return pane
            }
        }
        return nil
    }

    private func notificationInfo(sessionID: String) -> PCodeSessionInfo? {
        if let info = historyByID[sessionID] ?? allHistory.first(where: { $0.id == sessionID }) { return info }
        if PCodeSessionAttention.isSafeSessionID(sessionID) {
            let sessionDir = PCodeSessionInfo.root.appendingPathComponent(sessionID, isDirectory: true)
            let infoURL = sessionDir.appendingPathComponent("session.json", isDirectory: false)
            if !PCodeSessionAttention.isSymlink(sessionDir),
               !PCodeSessionAttention.isSymlink(infoURL),
               let data = try? Data(contentsOf: infoURL),
               let info = try? JSONDecoder().decode(PCodeSessionInfo.self, from: data),
               info.id == sessionID
            {
                return info
            }
        }
        return nil
    }

    @MainActor
    @discardableResult
    private func replyToSessionAttention(_ event: PCodeSessionAttention, answer: String, inline: Bool) async -> Bool {
        let sessionID = event.sessionID
        guard !answer.isEmpty, !sessionID.isEmpty,
              let current = sessionAttention[sessionID], current.isPersistentAttention,
              current.id == event.id,
              PCodeSessionAttention.load(sessionID: sessionID)?.id == current.id else { return false }
        let existing = panes.first { $0.sessionID == sessionID }
        guard existing != nil || PCodeNativeComposer.enabled else { return false }
        guard let pane = existing ?? notificationInfo(sessionID: sessionID).flatMap({ open($0, select: false) }),
              pane.sessionID == sessionID else { return false }
        if let composer = pane.composer {
            // Never queue an answer behind a trust prompt or reconnect. A newly opened
            // pane can take a few seconds to attach, during which the question can change.
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while composer.connection == .starting && ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
            }
            guard composer.connection == .attached, pane.composer === composer,
                  panes.contains(where: { $0 === pane }), pane.sessionID == sessionID,
                  sessionAttention[sessionID]?.id == event.id,
                  PCodeSessionAttention.load(sessionID: sessionID)?.id == event.id else { return false }
            // Keep the composer's one-shot override for the user's next typed prompt.
            let accepted: Bool = await withCheckedContinuation { continuation in
                composer.request("submit", [answer, composer.sendMode]) { _, error in
                    continuation.resume(returning: error == nil)
                }
            }
            guard accepted else { return false }
            composer.onUserSubmit?()
        } else if inline, existing != nil, let surfaceModel = pane.surface?.surfaceModel {
            // Preserve inline chips for a live terminal. Raw keystrokes have no acceptance
            // signal, so never use them for a notification's background reply.
            surfaceModel.sendText(answer + "\r")
        } else {
            return false
        }
        if sessionAttention[sessionID]?.id == current.id { dismissAttention(for: sessionID) }
        return true
    }

    @MainActor
    func markAllSessionsReadFromConductor(projectPath: String? = nil) {
        var params: [String: Any] = ["all": true, "unread": false]
        if let projectPath, !projectPath.isEmpty {
            params["project_path"] = projectPath
        }
        let result = PCodeConductorWorkspaceRPC.handle(
            action: "mark_read",
            params: params,
            workspace: self
        )
        let count = (result["updated_count"] as? Int) ?? 0
        let msg = count == 0
            ? "No unread sessions."
            : "Marked \(count) session\(count == 1 ? "" : "s") read."
        conductorPane?.composer?.showToast(msg)
    }

    /// Apply a Conductor model or effort change made in Settings to a live Conductor session.
    @MainActor
    func applyConductorDefaults(model: String? = nil, effort: String? = nil) {
        guard let composer = conductorPane?.composer else { return }
        if let model, !model.isEmpty {
            composer.selectModel(model)
        }
        if let effort, !effort.isEmpty {
            composer.setEffort(effort)
        }
    }

    @MainActor
    func teardownConductor() {
        if let controller = conductorWindowController {
            conductorWindowController = nil
            controller.closeProgrammatically()
        }
        conductorCancellable = nil
        conductorProfileSwitchGeneration &+= 1
        conductorPendingStopSessionID = nil
        conductorStopWaiters.removeAll()
        conductorStoppingSessionIDs.removeAll()
        showingConductor = false
        isConductorPoppedOut = false
        conductorPane?.composer?.stop()
        conductorPane = nil
    }

    @MainActor
    func openBrowser(for pane: PCodeSessionPane) {
        dismissDockedConductorIfNeeded()
        pane.browserPreviewID = nil
        select(pane)
        pane.inspectorState.openBrowser()
    }

    /// Reopen the sessions open at last quit, and every session a background
    /// host holds; if none reopen, stays on the inline project launcher.
    func restore() {
        // Not into a window that is quitting to restart (a Dock click while
        // its panes close): the relaunched app reopens them. Nor twice.
        guard !restarting, !restoring else { return }
        restoring = true
        folderOrderSyncSuppressionDepth += 1
        hasRestored = true
        PCodeStartupTrace.mark("restore start")
        let saved = UserDefaults.standard.stringArray(forKey: Self.openKey) ?? []
        if UserDefaults.standard.object(forKey: Self.openBackupKey) == nil {
            UserDefaults.standard.set(saved, forKey: Self.openBackupKey)
        }
        let marked = Self.restartMarker()
        let selectedID = UserDefaults.standard.string(forKey: Self.selectedKey)
        // Two things run at once: the history load (which fills the sidebar
        // as soon as it lands) and, off the main thread, the waits below.
        // The panes reopen when both are done.
        let steps = DispatchGroup()
        var loaded: [PCodeSessionInfo] = []
        steps.enter()
        reloadHistory { all in
            loaded = all
            steps.leave()
        }
        var ready: Set<String> = []
        var hosted: Set<String> = []
        var openElsewhere: Set<String> = []
        var liveHosts: [(id: String, pid: Int32, sessionID: String)] = []
        let savedHosts = Self.savedHostPanes()
        steps.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            // Sessions a Restart Pcode just moved may still be on their way
            // into their hosts.
            ready = PCodeSessionInfo.awaitRestarted(marked)
            PCodeStartupTrace.mark("restarted sessions awaited (\(marked.count))")
            // The panes launch next: without the login shell's env each runs
            // its own login shell to start pcode. Bounded; a slow shell
            // config falls back to that as before.
            PCodeWorkspaceMode.awaitLoginShellCache(timeout: 2)
            PCodeStartupTrace.mark("login-shell env awaited")
            // What `reopen` checks, read here rather than on the main thread.
            hosted = PCodeSessionInfo.hosted()
            openElsewhere = Set(saved.filter { !hosted.contains($0) && PCodeSessionInfo.isOpen($0) })
            if !savedHosts.isEmpty { liveHosts = PCodeSessionInfo.liveHostEntries() }
            steps.leave()
        }
        steps.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.restoring = false
            Self.clearRestartMarker()
            let reopen: ([PCodeSessionInfo]) -> Void = { [weak self] all in
                PCodeStartupTrace.mark("history loaded (\(all.count) sessions)")
                // Even when a session was opened meanwhile (restore waits on the
                // login shell): `open` skips one already here, and `reopen`
                // leaves the user's choice selected.
                guard let self else { return }
                self.reopen(
                    saved: saved, marked: Set(marked), ready: ready, all: all, selectedID: selectedID,
                    hosted: hosted, openElsewhere: openElsewhere)
                self.reopenHostPanes(savedHosts, live: liveHosts)
                // Everything open is back: forget touches of sessions that no longer are.
                let open = self.openSessionIDs
                if self.openTouched.keys.contains(where: { !open.contains($0) }) {
                    self.openTouched = self.openTouched.filter { open.contains($0.key) }
                }
                self.folderOrderSyncSuppressionDepth = max(0, self.folderOrderSyncSuppressionDepth - 1)
                self.syncFolderOrders()
                PCodeStartupTrace.mark("reopen done (\(self.panes.count) panes)")
            }
            // Restarted sessions' hosts registered during the wait: reload
            // to list them. Otherwise the load above is current enough.
            if marked.isEmpty {
                reopen(loaded)
            } else {
                self.reloadHistory(then: reopen)
            }
        }
    }

    /// Native-composer panes whose session had no id yet (no turn had run) are saved by
    /// their host instead, so a restart reattaches them rather than orphaning the host.
    private static let openHostsKey = "PCodeWorkspaceOpenHosts"

    struct SavedHostPane: Codable, Equatable {
        let hostID: String
        let directory: String
        let projectPath: String
    }

    static func savedHostPanes() -> [SavedHostPane] {
        guard let data = UserDefaults.standard.data(forKey: openHostsKey) else { return [] }
        return (try? JSONDecoder().decode([SavedHostPane].self, from: data)) ?? []
    }

    /// The saved host panes still worth reopening: native panes are on, their host is
    /// alive, and it holds no session that is open already.
    static func reopenableHostPanes(
        _ saved: [SavedHostPane], live: [(id: String, pid: Int32, sessionID: String)],
        openSessions: Set<String>, nativeEnabled: Bool
    ) -> [(pane: SavedHostPane, sessionID: String?)] {
        guard nativeEnabled else { return [] }
        return saved.compactMap { pane in
            guard PCode.valid(pane.hostID, length: 8...8, hex: true),
                  let entry = live.first(where: { $0.id == pane.hostID }) else { return nil }
            if !entry.sessionID.isEmpty, openSessions.contains(entry.sessionID) { return nil }
            return (pane, entry.sessionID.isEmpty ? nil : entry.sessionID)
        }
    }

    private func reopenHostPanes(_ saved: [SavedHostPane], live: [(id: String, pid: Int32, sessionID: String)]) {
        let reopenable = Self.reopenableHostPanes(
            saved, live: live, openSessions: Set(panes.compactMap(\.sessionID)),
            nativeEnabled: PCodeNativeComposer.enabled)
        for (savedPane, sessionID) in reopenable {
            let pane = makeNativePane(
                directory: savedPane.directory, projectPath: savedPane.projectPath,
                sessionID: sessionID, existingHostID: savedPane.hostID)
            adopt(pane)
            panes.append(pane)
        }
        if !reopenable.isEmpty {
            saveOpen()
            if selected == nil, let first = panes.first { select(first) }
        }
    }

    private var restoring = false
    /// True once initial startup restore has run (so later Dock clicks don't force-reopen closed hosts).
    private(set) var hasRestored = false

    private func reopen(
        saved: [String], marked: Set<String>, ready: Set<String>,
        all: [PCodeSessionInfo], selectedID: String?,
        hosted: Set<String>, openElsewhere: Set<String>
    ) {
        let infos = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let openedMeanwhile = !panes.isEmpty
        // Any session a host holds (`hosted`), even one a terminal is attached
        // to as well: `pcode -c` attaches to the host, and the window shows them all.
        let extra = all.map(\.id).filter { hosted.contains($0) && !saved.contains($0) }
        // Stale ones don't come back: they stay in recents (`expiredOpenIDs`). Never the
        // shown session, nor one a host holds or a restart just moved.
        let expired = Self.expiredOpenIDs(
            saved.compactMap { infos[$0] }.filter { !hosted.contains($0.id) && !marked.contains($0.id) && $0.id != selectedID },
            touched: openTouched, unseen: unseenIDs, now: Date())
        var asleep: [PCodeSessionInfo] = []
        for id in saved + extra where !expired.contains(id) {
            guard let info = infos[id] else { continue }
            // Not one open in another process (a terminal, another window)
            // without a host: that would start a copy of it here instead.
            // A restarted one may have been seen ready before its host
            // registered.
            let openable = hosted.contains(id) || (marked.contains(id) ? ready.contains(id) : !openElsewhere.contains(id))
            guard openable else { continue }
            // Lazy restore: only the shown session, and those whose host is
            // running anyway, start now; the rest wait to be selected.
            if Self.lazyRestore, id != selectedID, !hosted.contains(id), !marked.contains(id) {
                if !openSessionIDs.contains(id) { asleep.append(info) }
            } else {
                open(info, select: false)
            }
        }
        if !asleep.isEmpty { dormant += asleep }
        if !expired.isEmpty {
            NSLog("pcode: left %d expired open session(s) in recents", expired.count)
            saveOpen()
        }
        if openedMeanwhile {
            return
        } else if !panes.isEmpty {
            select(panes.first { $0.sessionID != nil && $0.sessionID == selectedID } ?? panes[0])
        } else if let first = dormant.first {
            wake(first.id)
        } else {
            // Nothing reopened: stay on the inline project launcher instead of spawning a blank session.
            launcherFocusTrigger += 1
        }
    }

    /// Reload the saved sessions off the main thread; only the newest load lands,
    /// and any callbacks queued by superseded loads still run once it completes.
    func reloadHistory(then done: (([PCodeSessionInfo]) -> Void)? = nil) {
        if let done { pendingHistoryCallbacks.append(done) }
        lastHistoryReload = Date()
        historyGeneration += 1
        let generation = historyGeneration
        let attnGen = attentionGeneration
        let unseen = unseenIDs
        let starred = starredSessionIDs
        let asleep = Set(dormant.map(\.id))
        let tracked = unseen.union(starred).union(asleep)
            .union(acknowledgedFailures.keys)
            .union(lastSeenTurns.keys)
            .union(stoppedUnseenAbsorbed.keys)
            .union(hostUnseenDismissed.keys)
        DispatchQueue.global(qos: .userInitiated).async {
            let hosted = PCodeSessionInfo.hosted()
            let split = PCodeSessionInfo.loadSplit(hosted: hosted)
            let all = split.listed.filter { !PCodeConductor.isConductorSession($0) }
            let archived = split.archived.filter { !PCodeConductor.isConductorSession($0) }
            // Probe `.lock` only for the handful of sessions whose `session.json` says "running"
            // without a live host (e.g. a plain CLI `pcode` in a terminal vs. a crashed process).
            let lockedRunning = Set(
                all.lazy
                    .filter { $0.status == "running" && !hosted.contains($0.id) }
                    .filter { PCodeSessionInfo.isOpen($0.id) }
                    .map(\.id)
            )
            let stoppedEntries = PCodeHostStatus.stoppedUnseenEntries()
            let attentionMap = PCodeSessionAttention.loadBatch(sessionIDs: all.map(\.id))
            // Sessions deleted outside the app (no directory left at all).
            // String paths: `URL.appendingPathComponent` stats each one to guess a directory hint.
            let rootPath = PCodeSessionInfo.root.path
            let base = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            let gone = tracked.filter {
                !FileManager.default.fileExists(atPath: base + $0)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.historyGeneration else { return }
                if all != self.allHistory { self.allHistory = all }
                var mergedAttention = attentionMap.filter { sid, attn in
                    self.dismissedAttentionIDs[sid] != attn.id
                }
                if attnGen != self.attentionGeneration {
                    // Preserve any live kqueue notifications received while reloadHistory was scanning.
                    for (sid, liveAttn) in self.sessionAttention {
                        if self.dismissedAttentionIDs[sid] != liveAttn.id {
                            mergedAttention[sid] = liveAttn
                        }
                    }
                }
                // Drop dismissed IDs once disk no longer reports them.
                for (sid, dismissedID) in self.dismissedAttentionIDs where attentionMap[sid]?.id != dismissedID {
                    self.dismissedAttentionIDs.removeValue(forKey: sid)
                }
                if mergedAttention != self.sessionAttention { self.sessionAttention = mergedAttention }
                if archived != self.archivedHistory { self.archivedHistory = archived }
                // Archived elsewhere (CLI, /resume) while dormant here: it leaves the sidebar too.
                let archivedIDs = Set(archived.map(\.id))
                if self.dormant.contains(where: { archivedIDs.contains($0.id) }) {
                    self.dormant.removeAll { archivedIDs.contains($0.id) }
                    self.saveOpen()
                }
                self.hostedAtLastLoad = hosted
                if lockedRunning != self.lockedRunningIDs { self.lockedRunningIDs = lockedRunning }
                if !gone.isEmpty {
                    self.unseenIDs.subtract(gone)
                    self.unreadOpenedAt = self.unreadOpenedAt.filter { !gone.contains($0.key) }
                    self.lastSeenPositions = self.lastSeenPositions.filter { !gone.contains($0.key) }
                    self.lastSeenTurns = self.lastSeenTurns.filter { !gone.contains($0.key) }
                    self.stoppedUnseenAbsorbed = self.stoppedUnseenAbsorbed.filter { !gone.contains($0.key) }
                    self.hostUnseenDismissed = self.hostUnseenDismissed.filter { !gone.contains($0.key) }
                    self.acknowledgedFailures = self.acknowledgedFailures.filter { !gone.contains($0.key) }
                    self.starredSessionIDs.subtract(gone)
                    if self.dormant.contains(where: { gone.contains($0.id) }) {
                        self.dormant.removeAll { gone.contains($0.id) }
                        self.saveOpen()
                    }
                }
                // First launch with disk-derived failure indicators: acknowledge pre-existing
                // old failures so historical sessions don't flood the sidebar red.
                if !self.failuresSeeded {
                    var seeded = self.acknowledgedFailures
                    for info in all {
                        let disk = PCodeSidebarStatus.diskActivity(
                            status: info.status,
                            isHostAlive: hosted.contains(info.id) || self.allHostStatuses[info.id] != nil,
                            isLockHeld: lockedRunning.contains(info.id))
                        if disk == .failed {
                            seeded[info.id] = PCodeSidebarStatus.failureToken(turns: info.turns, status: info.status)
                        }
                    }
                    self.acknowledgedFailures = seeded
                    self.failuresSeeded = true
                }
                // Reconcile unread state from persisted turn counts and remembered stopped hosts.
                let viewedID = self.selectedPane.flatMap { self.isViewed($0) ? $0.sessionID : nil }
                let reconciled = PCodeUnread.reconcileTurnCounts(
                    sessions: all.map { ($0.id, $0.turns) },
                    lastSeenTurns: self.lastSeenTurns,
                    seeded: self.lastSeenTurnsSeeded,
                    currentUnseen: self.unseenIDs,
                    viewedSessionID: viewedID,
                    stoppedUnseen: stoppedEntries.mapValues(\.updated),
                    stoppedAbsorbed: self.stoppedUnseenAbsorbed,
                    stoppedUnseenTokens: stoppedEntries.compactMapValues(\.hostUnseenToken),
                    dismissedHostTokens: self.hostUnseenDismissed)
                self.lastSeenTurns = reconciled.lastSeenTurns
                self.stoppedUnseenAbsorbed = reconciled.stoppedAbsorbed
                self.hostUnseenDismissed = reconciled.dismissedHostTokens
                if !self.lastSeenTurnsSeeded { self.lastSeenTurnsSeeded = true }
                if !reconciled.newlyUnseen.isEmpty {
                    for id in reconciled.newlyUnseen {
                        if let pane = self.panes.first(where: { $0.sessionID == id }) {
                            self.markUnseen(pane)
                        } else {
                            self.hostUnseenDismissed[id] = nil
                            self.unseenIDs.insert(id)
                        }
                    }
                }
                self.publishHistory()
                self.syncWatchedTaskProjects()
                if Self.firesSchedules, !self.schedulesByProject.isEmpty {
                    self.archiveSettledScheduleRuns()
                }
                PCodeStartupTrace.mark("sidebar history set", once: true)
                let callbacks = self.pendingHistoryCallbacks
                self.pendingHistoryCallbacks.removeAll()
                callbacks.forEach { $0(all) }
            }
        }
    }

    /// Reload history shortly, folding in every request until then: at launch
    /// each restored pane reports its session and host, one reload apiece.
    func scheduleHistoryReload() {
        guard historyReloadWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.historyReloadWork = nil
            self.reloadHistory()
        }
        historyReloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.historyReloadCoalesce, execute: work)
    }

    private var historyReloadWork: DispatchWorkItem?
    private static let historyReloadCoalesce: TimeInterval = 0.25

    private var historyGeneration = 0
    private var pendingHistoryCallbacks: [([PCodeSessionInfo]) -> Void] = []

    /// Recent sessions a folder shows before "Show more…".
    static let initialRecentLimit = 5
    /// How many more each "Show more…" click reveals.
    static let recentPageSize = 50

    /// Re-slice `allHistory` into `history` (in memory, no disk), publishing
    /// only what changed: the usual periodic reload doesn't redraw the sidebar.
    /// Unseen, running, and unacknowledged-failed sessions always show, so their
    /// folder's indicators always have a row to point at.
    private func publishHistory() {
        // A hosted session with no turn is listed only because it is hosted;
        // others are open, detached (`detachedHostStatuses`), or plain recents.
        let hostedOnly = allHistory.lazy.filter { $0.turns == 0 && self.hostedAtLastLoad.contains($0.id) }.map(\.id)
        let activeDisk = allHistory.lazy.filter { info in
            let res = PCodeSidebarStatus.resolve(
                host: self.allHostStatuses[info.id],
                info: info,
                isLockHeld: self.lockedRunningIDs.contains(info.id),
                acknowledgedToken: self.acknowledgedFailures[info.id])
            return res.activity == .failed || res.activity == .running || res.activity == .waiting
        }.map(\.id)
        let keep = starredSessionIDs
            .union(unseenIDs)
            .union(openSessionIDs)
            .union(detachedHostStatuses.keys)
            .union(hostedOnly)
            .union(activeDisk)
        // Preserve the project slice for folder discovery, but also load the newest
        // global page. A busy project's 13th row can outrank every other project's first.
        let slice = Self.sliceHistory(
            allHistory, keep: keep, recentLimits: recentLimits, defaultLimit: Self.initialRecentLimit,
            globalLimit: sidebarHistoryLimit, hidden: hiddenFolders)
        if slice.sessions != history { history = slice.sessions }
        if slice.remaining != remainingRecentCounts { remainingRecentCounts = slice.remaining }
        syncActivityTracker()
        syncFolderOrders()
    }

    /// Reconcile per-row running/waiting entry timestamps so the conveyor-belt sections
    /// preserve start order across host heartbeats and history reloads.
    private func syncActivityTracker() {
        var entries: [(key: String, activity: PCodeSessionPane.Activity, fallbackDate: Date?)] = []
        entries.reserveCapacity(panes.count + dormant.count + detachedHostStatuses.count)
        for pane in panes {
            let row = PCodeSidebarRow.pane(pane)
            entries.append((row.key, activity(for: row), nil))
        }
        for info in dormant {
            let row = PCodeSidebarRow.dormant(info)
            entries.append((row.key, activity(for: row), nil))
        }
        for (id, host) in detachedHostStatuses {
            let saved = historyByID[id]
            let res = PCodeSidebarStatus.resolve(
                host: host,
                info: saved,
                isLockHeld: lockedRunningIDs.contains(id),
                acknowledgedToken: acknowledgedFailures[id])
            let fallback = host.updated > 0 ? Date(timeIntervalSince1970: host.updated) : nil
            entries.append((PCodeUnread.key(sessionID: id, paneID: nil), res.activity, fallback))
        }
        for id in lockedRunningIDs where !openSessionIDs.contains(id) && detachedHostStatuses[id] == nil {
            entries.append((PCodeUnread.key(sessionID: id, paneID: nil), .running, nil))
        }
        activityTracker.sync(activities: entries)
        if let sticky = statusGroupSticky,
           entries.contains(where: { $0.key == sticky.key && $0.activity == .running }) {
            statusGroupSticky = nil
        }
        pruneExpandedActiveForkParents()
        syncKeepAwake()
    }

    /// True when any pane, Conductor, detached host, or CLI session currently has active work.
    var hasActiveRunningSession: Bool {
        if let conductorPane, conductorPane.activity == .running { return true }
        if panes.contains(where: { activity(for: .pane($0)) == .running }) { return true }
        if dormant.contains(where: { activity(for: .dormant($0)) == .running }) { return true }
        if detachedHostStatuses.values.contains(where: { $0.isWorking && !$0.waitingForUser }) { return true }
        if !lockedRunningIDs.isEmpty { return true }
        return false
    }

    private func syncKeepAwake() {
        let working = hasActiveRunningSession
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                PCodeKeepAwake.shared.setWorkspaceWorking(working)
            }
        } else {
            DispatchQueue.main.async {
                PCodeKeepAwake.shared.setWorkspaceWorking(working)
            }
        }
    }

    /// Of `all` (newest first), every session in `keep` plus each project's
    /// newest `recentLimits[project]` (else `defaultLimit`) others, in order,
    /// plus the first `globalLimit` visible non-kept rows across projects.
    /// Return the exact count of the others left out per project.
    static func sliceHistory(
        _ all: [PCodeSessionInfo], keep: Set<String>, recentLimits: [String: Int], defaultLimit: Int,
        globalLimit: Int = 0, hidden: Set<String> = []
    ) -> (sessions: [PCodeSessionInfo], remaining: [String: Int]) {
        var globalRemaining = globalLimit
        var sessions: [PCodeSessionInfo] = []
        var shown: [String: Int] = [:]
        var remaining: [String: Int] = [:]
        for info in all {
            if keep.contains(info.id) {
                sessions.append(info)
                continue
            }
            let project = info.normalizedProjectPath
            let count = shown[project, default: 0]
            let inPage = globalRemaining > 0 && !hidden.contains(project)
            if inPage { globalRemaining -= 1 }
            if inPage || count < (recentLimits[project] ?? defaultLimit) {
                shown[project] = count + 1
                sessions.append(info)
            } else {
                remaining[project, default: 0] += 1
            }
        }
        return (sessions, remaining)
    }

    @Published private var idleHistoryLimit = PCodeSidebarPreview.limit
    @Published private var recentHistoryLimit = PCodeWorkspace.recentPageSize

    var sidebarHistoryLimit: Int {
        switch sidebarGroupMode {
        case .project: return 0
        case .status: return idleHistoryLimit
        case .none: return recentHistoryLimit
        }
    }

    var olderSidebarCount: Int {
        remainingRecentCounts.reduce(0) { total, entry in
            total + (hiddenFolders.contains(entry.key) ? 0 : entry.value)
        }
    }

    func showOlderSidebarSessions() {
        switch sidebarGroupMode {
        case .project: return
        case .status: idleHistoryLimit += Self.recentPageSize
        case .none: recentHistoryLimit += Self.recentPageSize
        }
        publishHistory()
    }

    func resetSidebarHistory() {
        idleHistoryLimit = PCodeSidebarPreview.limit
        publishHistory()
    }

    /// "Show more…": reveal the next page of a folder's recent sessions.
    func showMoreRecent(_ path: String) {
        recentLimits[path] = (recentLimits[path] ?? Self.initialRecentLimit) + Self.recentPageSize
    }

    /// Folders explicitly added to the sidebar (may have no sessions yet).
    @Published var pinnedFolders: [String] = (UserDefaults.standard.stringArray(forKey: PCodeWorkspace.pinnedKey) ?? [])
        .map(PCodeWorkspace.normalizePath) {
        didSet {
            UserDefaults.standard.set(pinnedFolders, forKey: Self.pinnedKey)
            syncFolderOrders()
        }
    }
    /// Folders the user hid from the sidebar (never deletes sessions on disk).
    @Published var hiddenFolders: Set<String> = Set(
        (UserDefaults.standard.stringArray(forKey: PCodeWorkspace.hiddenKey) ?? []).map(PCodeWorkspace.normalizePath)
    ) {
        didSet {
            guard hiddenFolders != oldValue else { return }
            UserDefaults.standard.set(Array(hiddenFolders), forKey: Self.hiddenKey)
            publishHistory() // Refill the global page and sync folder order.
        }
    }
    /// Stable persisted folder order for the active (live) section.
    @Published private(set) var activeFolderOrder: [String] = PCodeFolderOrdering.normalize(
        UserDefaults.standard.stringArray(forKey: PCodeWorkspace.activeFolderOrderKey) ?? []
    ) {
        didSet {
            if activeFolderOrder != oldValue {
                UserDefaults.standard.set(activeFolderOrder, forKey: Self.activeFolderOrderKey)
            }
        }
    }
    /// Stable persisted folder order for the inactive (non-live) section.
    @Published private(set) var inactiveFolderOrder: [String] = PCodeFolderOrdering.normalize(
        UserDefaults.standard.stringArray(forKey: PCodeWorkspace.inactiveFolderOrderKey) ?? []
    ) {
        didSet {
            if inactiveFolderOrder != oldValue {
                UserDefaults.standard.set(inactiveFolderOrder, forKey: Self.inactiveFolderOrderKey)
            }
        }
    }
    /// Folders that were active on the last sync (or deactivated before their saved session
    /// appeared in `history`), so newly deactivated folders land at the top of Inactive.
    private var previouslyActiveFolders: Set<String> = []
    /// Nesting counter suppressing intermediate `syncFolderOrders()` calls during compound
    /// transitions (e.g. startup restore, waking dormant panes, opening/removing folders).
    private var folderOrderSyncSuppressionDepth = 0

    private func withDeferredFolderOrderSync(_ body: () -> Void) {
        folderOrderSyncSuppressionDepth += 1
        defer {
            folderOrderSyncSuppressionDepth = max(0, folderOrderSyncSuppressionDepth - 1)
            syncFolderOrders()
        }
        body()
    }
    /// Collapsed project folders in the sidebar.
    @Published var collapsedFolders: Set<String> = Set(
        (UserDefaults.standard.stringArray(forKey: PCodeWorkspace.collapsedKey) ?? []).map(PCodeWorkspace.normalizePath)
    ) {
        didSet { UserDefaults.standard.set(Array(collapsedFolders), forKey: Self.collapsedKey) }
    }
    /// Whether the inactive folders below the active ones are unfolded (folded by default).
    @Published var inactiveFoldersExpanded: Bool = PCodeInactiveFolders.isExpanded() {
        didSet { PCodeInactiveFolders.setExpanded(inactiveFoldersExpanded) }
    }
    /// Parent session IDs whose nested forks are currently collapsed in Idle / Classic mode.
    @Published var collapsedForkParents: Set<String> = []
    /// Parent session IDs whose quiet/idle forks have been explicitly expanded while the
    /// family is in an active status section (`Inbox` / `Running`).
    @Published var expandedActiveForkParents: Set<String> = []
    /// Per folder, how many recent sessions to show once the user clicked
    /// "Show more…" (`initialRecentLimit` otherwise); collapsing resets it.
    @Published private(set) var recentLimits: [String: Int] = [:] {
        didSet {
            if recentLimits != oldValue { publishHistory() }
        }
    }
    /// Starred session IDs (always float to the top of their folder).
    @Published private(set) var starredSessionIDs: Set<String> = Set(
        UserDefaults.standard.stringArray(forKey: PCodeWorkspace.starredKey) ?? []
    ) {
        didSet {
            if starredSessionIDs != oldValue {
                UserDefaults.standard.set(Array(starredSessionIDs), forKey: Self.starredKey)
                publishHistory()
            }
        }
    }
    /// User-dragged heights for folder sections (nil = auto-fit).
    @Published private(set) var folderHeights: [String: CGFloat] = {
        guard let stored = UserDefaults.standard.dictionary(forKey: PCodeWorkspace.folderHeightsKey) as? [String: Double] else {
            return [:]
        }
        var result: [String: CGFloat] = [:]
        for (path, value) in stored where value > 0 {
            result[PCodeWorkspace.normalizePath(path)] = PCodeSidebarLayout.clampedFolderHeight(CGFloat(value))
        }
        return result
    }() {
        didSet {
            if folderHeights != oldValue {
                let raw = folderHeights.mapValues { Double($0) }
                UserDefaults.standard.set(raw, forKey: Self.folderHeightsKey)
            }
        }
    }
    /// Whether the ⌘⇧N floating Command Center overlay is open (used when a session pane is active).
    @Published var showingDirectoryPicker = false
    /// Incremented to focus the inline project launcher when no session pane is open.
    @Published var launcherFocusTrigger = 0

    /// Saved sidebar width in points (clamped at layout time to the current window width).
    @Published var sidebarWidth: CGFloat = {
        let stored = UserDefaults.standard.double(forKey: PCodeWorkspace.sidebarWidthKey)
        return stored > 0
            ? PCodeSidebarLayout.clampedWidth(CGFloat(stored), totalWidth: 0)
            : PCodeSidebarLayout.defaultWidth
    }() {
        didSet { UserDefaults.standard.set(Double(sidebarWidth), forKey: Self.sidebarWidthKey) }
    }

    /// When true, the sidebar hides off the left edge and slides the layout over on hover.
    @Published var sidebarAutoHide: Bool = UserDefaults.standard.bool(forKey: PCodeWorkspace.sidebarAutoHideKey) {
        didSet {
            UserDefaults.standard.set(sidebarAutoHide, forKey: Self.sidebarAutoHideKey)
            if !sidebarAutoHide {
                cancelSidebarReveal()
                cancelSidebarHide()
                sidebarRevealed = false
            }
            syncSidebarMouseMonitor()
        }
    }

    /// Whether the auto-hiding sidebar is currently slid open.
    @Published var sidebarRevealed = false

    var sidebarVisible: Bool {
        PCodeDestinationLayout.sidebarVisible(autoHide: sidebarAutoHide, revealed: sidebarRevealed)
    }

    /// True while the user is dragging the sidebar's right resize handle.
    var isResizingSidebar = false {
        didSet {
            if isResizingSidebar { cancelSidebarHide() }
        }
    }

    /// True while a Finder folder drag is hovering over the sidebar.
    var isSidebarDropTargeted = false {
        didSet {
            if isSidebarDropTargeted {
                cancelSidebarHide()
            } else {
                scheduleSidebarHideIfPointerOutside()
            }
        }
    }

    /// True while the user is dragging a sidebar project folder to reorder it.
    var isDraggingFolder = false {
        didSet {
            if isDraggingFolder {
                cancelSidebarHide()
            } else {
                scheduleSidebarHideIfPointerOutside()
            }
        }
    }

    private var sidebarMonitoringActive = false
    private var sidebarMouseMonitor: Any?
    private var sidebarRevealWork: DispatchWorkItem?
    private var sidebarHideWork: DispatchWorkItem?
    private var menuTrackingDepth = 0
    private static let sidebarRevealDelay: TimeInterval = 0.05
    private static let sidebarHideDelay: TimeInterval = 0.22

    private static let pinnedKey = "PCodeWorkspacePinnedFolders"
    private static let hiddenKey = "PCodeWorkspaceHiddenFolders"
    private static let collapsedKey = "PCodeWorkspaceCollapsedFolders"
    private static let starredKey = "PCodeWorkspaceStarredSessions"
    private static let folderHeightsKey = "PCodeWorkspaceFolderHeights"
    private static let activeFolderOrderKey = "PCodeWorkspaceActiveFolderOrder"
    private static let inactiveFolderOrderKey = "PCodeWorkspaceInactiveFolderOrder"
    private static let sidebarWidthKey = "PCodeWorkspaceSidebarWidth"
    private static let sidebarAutoHideKey = "PCodeWorkspaceSidebarAutoHide"
    private static let sidebarSortModeKey = "PCodeWorkspaceSidebarSortMode"
    /// Named for the old Flat List / Project Folders setting; `PCodeSidebarGroupMode` keeps its values.
    private static let sidebarGroupModeKey = "PCodeWorkspaceSidebarLayoutMode"

    func setSidebarGroupMode(_ mode: PCodeSidebarGroupMode) {
        guard sidebarGroupMode != mode else { return }
        peek.clearHoverAndUnpinned()
        sidebarGroupMode = mode
    }

    func setSidebarSortMode(_ mode: PCodeSidebarSortMode) {
        guard sidebarSortMode != mode else { return }
        peek.clearHoverAndUnpinned()
        if mode != .byStatus {
            expandedActiveForkParents.removeAll()
        }
        sidebarSortMode = mode
    }

    func toggleSidebarSortMode() {
        setSidebarSortMode(sidebarSortMode == .byStatus ? .classic : .byStatus)
    }

    func isStarred(_ sessionID: String?) -> Bool {
        guard let sessionID, !sessionID.isEmpty else { return false }
        return starredSessionIDs.contains(sessionID)
    }

    func toggleStar(_ sessionID: String) {
        guard !sessionID.isEmpty else { return }
        setStarred(!starredSessionIDs.contains(sessionID), sessionID: sessionID)
    }

    func setStarred(_ starred: Bool, sessionID: String) {
        guard !sessionID.isEmpty else { return }
        // The row moves between ForEach blocks, so SwiftUI may never send it hover(false).
        peek.clearHover(sessionID: sessionID)
        if starred {
            starredSessionIDs.insert(sessionID)
        } else {
            starredSessionIDs.remove(sessionID)
        }
    }

    func setFolderHeight(_ height: CGFloat, maxHeight: CGFloat? = nil, for path: String) {
        let normalized = Self.normalizePath(path)
        let clamped = PCodeSidebarLayout.clampedFolderHeight(height, maxHeight: maxHeight)
        guard folderHeights[normalized] != clamped else { return }
        folderHeights[normalized] = clamped
    }

    func resetFolderHeight(for path: String) {
        let normalized = Self.normalizePath(path)
        guard folderHeights[normalized] != nil else { return }
        folderHeights.removeValue(forKey: normalized)
    }

    func effectiveSidebarWidth(in totalWidth: CGFloat) -> CGFloat {
        PCodeSidebarLayout.clampedWidth(sidebarWidth, totalWidth: totalWidth)
    }

    func resetSidebarWidth() {
        sidebarWidth = PCodeSidebarLayout.defaultWidth
    }

    func toggleSidebarAutoHide() {
        // Hiding the sidebar puts its search away too, rather than strand it out of sight.
        if !sidebarAutoHide { MainActor.assumeIsolated { endSessionSearch() } }
        cancelSidebarReveal()
        cancelSidebarHide()
        isResizingSidebar = false
        if sidebarAutoHide {
            sidebarAutoHide = false
        } else {
            sidebarRevealed = false
            sidebarAutoHide = true
            restoreFocusAfterSidebarHide()
        }
    }

    func startSidebarMonitoring() {
        sidebarMonitoringActive = true
        syncSidebarMouseMonitor()
    }

    func stopSidebarMonitoring() {
        sidebarMonitoringActive = false
        cancelSidebarReveal()
        cancelSidebarHide()
        if let sidebarMouseMonitor {
            NSEvent.removeMonitor(sidebarMouseMonitor)
            self.sidebarMouseMonitor = nil
        }
    }

    private func syncSidebarMouseMonitor() {
        if sidebarMonitoringActive && sidebarAutoHide {
            guard sidebarMouseMonitor == nil else { return }
            sidebarMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
                self?.handleSidebarMouseMoved(event)
                return event
            }
        } else if let sidebarMouseMonitor {
            NSEvent.removeMonitor(sidebarMouseMonitor)
            self.sidebarMouseMonitor = nil
        }
    }

    private func handleSidebarMouseMoved(_ event: NSEvent) {
        guard sidebarAutoHide, let window, event.window === window,
              window.isKeyWindow, window.attachedSheet == nil,
              !showingDirectoryPicker
        else { return }
        let bounds = window.contentLayoutRect
        let point = event.locationInWindow
        if !sidebarRevealed {
            if event.type == .mouseMoved && NSEvent.pressedMouseButtons == 0
                && PCodeSidebarLayout.shouldReveal(at: point, in: bounds) {
                scheduleSidebarReveal()
            } else {
                cancelSidebarReveal()
            }
        } else {
            cancelSidebarReveal()
            let width = effectiveSidebarWidth(in: bounds.width)
            if PCodeSidebarLayout.isInsideRevealedZone(at: point, in: bounds, sidebarWidth: width) {
                cancelSidebarHide()
            } else {
                scheduleSidebarHide()
            }
        }
    }

    func sidebarHoverChanged(_ hovering: Bool) {
        guard sidebarAutoHide else { return }
        if hovering {
            cancelSidebarHide()
        } else {
            scheduleSidebarHideIfPointerOutside()
        }
    }

    private var canAutoHideSidebar: Bool {
        sidebarAutoHide && sidebarRevealed
            && !sessionSearchActive
            && !isResizingSidebar
            && !isSidebarDropTargeted
            && !isDraggingFolder
            && menuTrackingDepth == 0
            && !peek.isShowing
            && window?.attachedSheet == nil
    }

    private func isPointerInsideRevealedSidebar() -> Bool {
        guard let window else { return false }
        let bounds = window.contentLayoutRect
        let width = effectiveSidebarWidth(in: bounds.width)
        let point = window.mouseLocationOutsideOfEventStream
        return PCodeSidebarLayout.isInsideRevealedZone(at: point, in: bounds, sidebarWidth: width)
    }

    private func cancelSidebarReveal() {
        sidebarRevealWork?.cancel()
        sidebarRevealWork = nil
    }

    private func scheduleSidebarReveal() {
        guard sidebarRevealWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.sidebarRevealWork = nil
            guard self.sidebarAutoHide, !self.sidebarRevealed,
                  let window = self.window, window.isKeyWindow,
                  window.attachedSheet == nil, !self.showingDirectoryPicker,
                  NSEvent.pressedMouseButtons == 0
            else { return }
            let point = window.mouseLocationOutsideOfEventStream
            if PCodeSidebarLayout.shouldReveal(at: point, in: window.contentLayoutRect) {
                self.cancelSidebarHide()
                self.sidebarRevealed = true
            }
        }
        sidebarRevealWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sidebarRevealDelay, execute: work)
    }

    private func cancelSidebarHide() {
        sidebarHideWork?.cancel()
        sidebarHideWork = nil
    }

    func scheduleSidebarHide() {
        guard canAutoHideSidebar else { return }
        cancelSidebarHide()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.canAutoHideSidebar, !self.isPointerInsideRevealedSidebar() else { return }
            self.hideRevealedSidebar()
        }
        sidebarHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sidebarHideDelay, execute: work)
    }

    func scheduleSidebarHideIfPointerOutside() {
        guard canAutoHideSidebar else { return }
        if !isPointerInsideRevealedSidebar() {
            scheduleSidebarHide()
        }
    }

    private func hideRevealedSidebar() {
        guard sidebarRevealed else { return }
        cancelSidebarHide()
        sidebarRevealed = false
        restoreFocusAfterSidebarHide()
    }

    private func restoreFocusAfterSidebarHide() {
        guard let window, window.isKeyWindow,
              window.attachedSheet == nil, !showingDirectoryPicker
        else { return }
        guard let pane = selectedPane else {
            launcherFocusTrigger += 1
            return
        }
        if let responder = window.firstResponder as? NSView, pane.ownsInput(responder) {
            return
        }
        DispatchQueue.main.async { pane.focusInput() }
    }

    func sidebarWindowDidResignKey() {
        cancelSidebarReveal()
        guard canAutoHideSidebar else { return }
        cancelSidebarHide()
        sidebarRevealed = false
    }

    func sidebarWindowWillClose() {
        cancelSidebarReveal()
        cancelSidebarHide()
        isResizingSidebar = false
        isSidebarDropTargeted = false
        isDraggingFolder = false
        sidebarRevealed = false
    }

    /// Canonical project path for an open pane (uses `session.json`'s `project` once loaded).
    func projectPath(for pane: PCodeSessionPane) -> String {
        info(for: pane)?.normalizedProjectPath ?? pane.projectPath
    }

    /// Partition visible sidebar folders into active (live) and inactive (non-live)
    /// candidate lists in their fallback discovery order.
    static func folderCandidates(
        panes: [PCodeSessionPane],
        projectPathForPane: (PCodeSessionPane) -> String,
        history: [PCodeSessionInfo],
        detachedHostStatuses: [String: PCodeHostStatus],
        pinnedFolders: [String],
        hiddenFolders: Set<String>,
        starredSessionIDs: Set<String> = [],
        dormant: [PCodeSessionInfo] = []
    ) -> (active: [String], inactive: [String]) {
        let openIDs = Set(panes.compactMap(\.sessionID)).union(dormant.map(\.id))
        var active: [String] = []
        var activeSeen: Set<String> = []
        func registerActive(_ path: String) {
            if activeSeen.insert(path).inserted { active.append(path) }
        }
        for pane in panes {
            registerActive(projectPathForPane(pane))
        }
        for info in dormant {
            registerActive(info.normalizedProjectPath)
        }
        for info in history where !openIDs.contains(info.id) && detachedHostStatuses[info.id] != nil {
            registerActive(info.normalizedProjectPath)
        }

        var inactive: [String] = []
        var inactiveSeen: Set<String> = []
        func registerInactive(_ path: String) {
            guard !activeSeen.contains(path) else { return }
            if inactiveSeen.insert(path).inserted { inactive.append(path) }
        }
        for path in pinnedFolders where !hiddenFolders.contains(path) {
            registerInactive(path)
        }
        for info in history where !openIDs.contains(info.id) && detachedHostStatuses[info.id] == nil {
            let project = info.normalizedProjectPath
            guard starredSessionIDs.contains(info.id) || !hiddenFolders.contains(project) else { continue }
            registerInactive(project)
        }
        return (active, inactive)
    }

    /// Record any newly seen active/inactive folders into persisted section orders so
    /// switching panes, hibernating/waking, or receiving messages never reshuffles them.
    private func syncFolderOrders() {
        guard folderOrderSyncSuppressionDepth == 0 else { return }
        let candidates = Self.folderCandidates(
            panes: panes,
            projectPathForPane: { projectPath(for: $0) },
            history: history,
            detachedHostStatuses: detachedHostStatuses,
            pinnedFolders: pinnedFolders,
            hiddenFolders: hiddenFolders,
            starredSessionIDs: starredSessionIDs,
            dormant: dormant.map { historyByID[$0.id] ?? $0 }
        )
        let reconciled = PCodeFolderOrdering.reconcile(
            activeCandidates: candidates.active,
            inactiveCandidates: candidates.inactive,
            activeOrder: activeFolderOrder,
            inactiveOrder: inactiveFolderOrder,
            previouslyActive: previouslyActiveFolders
        )
        previouslyActiveFolders = reconciled.trackedActive
        if reconciled.activeOrder != activeFolderOrder {
            activeFolderOrder = reconciled.activeOrder
        }
        if reconciled.inactiveOrder != inactiveFolderOrder {
            inactiveFolderOrder = reconciled.inactiveOrder
        }
    }

    /// Reorder a folder within its own section (active or inactive). Returns true when
    /// the visible order changed.
    @discardableResult
    func moveFolder(
        _ path: String,
        relativeTo targetPath: String,
        edge: PCodeFolderDropEdge,
        isActive: Bool
    ) -> Bool {
        let normalizedPath = Self.normalizePath(path)
        let normalizedTarget = Self.normalizePath(targetPath)
        let visiblePaths = projectGroups
            .filter { $0.isActive == isActive }
            .map(\.path)
        guard PCodeFolderOrdering.wouldChangeVisibleOrder(
            moving: normalizedPath,
            target: normalizedTarget,
            edge: edge,
            visiblePaths: visiblePaths
        ) else {
            return false
        }
        if isActive {
            activeFolderOrder = PCodeFolderOrdering.move(
                normalizedPath,
                relativeTo: normalizedTarget,
                edge: edge,
                in: activeFolderOrder,
                visiblePaths: visiblePaths
            )
        } else {
            inactiveFolderOrder = PCodeFolderOrdering.move(
                normalizedPath,
                relativeTo: normalizedTarget,
                edge: edge,
                in: inactiveFolderOrder,
                visiblePaths: visiblePaths
            )
        }
        return true
    }

    /// Pure grouping helper for sidebar folders: active (live) folders always appear above
    /// inactive (non-live) folders, each ordered by its persisted section order so switching
    /// panes, hibernating/waking, or receiving messages does not reshuffle folders.
    /// Within each folder, starred sessions sort first, open panes sort by session creation time
    /// descending, and hosted/recent sessions sort by last active descending.
    static func buildProjectGroups(
        panes: [PCodeSessionPane],
        projectPathForPane: (PCodeSessionPane) -> String,
        history: [PCodeSessionInfo],
        detachedHostStatuses: [String: PCodeHostStatus],
        pinnedFolders: [String],
        hiddenFolders: Set<String>,
        starredSessionIDs: Set<String> = [],
        remainingRecentCounts: [String: Int] = [:],
        sortDateForPane: ((PCodeSessionPane) -> Date)? = nil,
        dormant: [PCodeSessionInfo] = [],
        isBlankPane: (PCodeSessionPane) -> Bool = { $0.isBlank },
        activityForRow: ((PCodeSidebarRow) -> PCodeSessionPane.Activity)? = nil,
        activeFolderOrder: [String] = [],
        inactiveFolderOrder: [String] = []
    ) -> [PCodeProjectGroup] {
        let openIDs = Set(panes.compactMap(\.sessionID)).union(dormant.map(\.id))

        var openByProject: [String: [PCodeSessionPane]] = [:]
        for pane in panes {
            let project = projectPathForPane(pane)
            openByProject[project, default: []].append(pane)
        }
        var dormantByProject: [String: [PCodeSessionInfo]] = [:]
        for info in dormant {
            let project = info.normalizedProjectPath
            dormantByProject[project, default: []].append(info)
        }
        var hostedByProject: [String: [PCodeHostedSession]] = [:]
        for info in history where !openIDs.contains(info.id) {
            guard let host = detachedHostStatuses[info.id] else { continue }
            let project = info.normalizedProjectPath
            hostedByProject[project, default: []].append(PCodeHostedSession(info: info, host: host))
        }
        var recentByProject: [String: [PCodeSessionInfo]] = [:]
        for info in history where !openIDs.contains(info.id) && detachedHostStatuses[info.id] == nil {
            let project = info.normalizedProjectPath
            let hasStarred = starredSessionIDs.contains(info.id)
            guard hasStarred || !hiddenFolders.contains(project) || openByProject[project] != nil
                || dormantByProject[project] != nil || hostedByProject[project] != nil else { continue }
            recentByProject[project, default: []].append(info)
        }

        let candidates = folderCandidates(
            panes: panes,
            projectPathForPane: projectPathForPane,
            history: history,
            detachedHostStatuses: detachedHostStatuses,
            pinnedFolders: pinnedFolders,
            hiddenFolders: hiddenFolders,
            starredSessionIDs: starredSessionIDs,
            dormant: dormant
        )
        let order = PCodeFolderOrdering.orderedPaths(candidates: candidates.active, savedOrder: activeFolderOrder)
            + PCodeFolderOrdering.orderedPaths(candidates: candidates.inactive, savedOrder: inactiveFolderOrder)

        return order.map { path in
            // A blank pane (a draft, `PCodeBlankPane`) leads its project's open rows.
            let sortedOpen = (openByProject[path] ?? []).sorted { lhs, rhs in
                let lhsBlank = isBlankPane(lhs)
                if lhsBlank != isBlankPane(rhs) { return lhsBlank }
                let lhsStarred = lhs.sessionID.map(starredSessionIDs.contains) == true
                let rhsStarred = rhs.sessionID.map(starredSessionIDs.contains) == true
                if lhsStarred != rhsStarred { return lhsStarred }
                let lhsDate = sortDateForPane?(lhs) ?? lhs.createdAt
                let rhsDate = sortDateForPane?(rhs) ?? rhs.createdAt
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            // Open rows, live or dormant, by the same key: starred, then newest session first.
            let rows = (openByProject[path] ?? []).map(PCodeOpenRow.pane)
                + (dormantByProject[path] ?? []).map(PCodeOpenRow.dormant)
            func rowDate(_ row: PCodeOpenRow) -> Date {
                switch row {
                case .pane(let pane): return sortDateForPane?(pane) ?? pane.createdAt
                case .dormant(let info): return info.createdDate ?? .distantPast
                }
            }
            func rowBlank(_ row: PCodeOpenRow) -> Bool {
                if case .pane(let pane) = row { return isBlankPane(pane) }
                return false
            }
            let sortedRows = rows.sorted { lhs, rhs in
                let lhsBlank = rowBlank(lhs)
                if lhsBlank != rowBlank(rhs) { return lhsBlank }
                let lhsStarred = lhs.sessionID.map(starredSessionIDs.contains) == true
                let rhsStarred = rhs.sessionID.map(starredSessionIDs.contains) == true
                if lhsStarred != rhsStarred { return lhsStarred }
                let lhsDate = rowDate(lhs)
                let rhsDate = rowDate(rhs)
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id < rhs.id
            }
            let sortedHosted = (hostedByProject[path] ?? []).sorted { lhs, rhs in
                let lhsStarred = starredSessionIDs.contains(lhs.id)
                let rhsStarred = starredSessionIDs.contains(rhs.id)
                if lhsStarred != rhsStarred { return lhsStarred }
                let lhsDate = lhs.updatedDate ?? .distantPast
                let rhsDate = rhs.updatedDate ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id < rhs.id
            }
            let sortedRecent = (recentByProject[path] ?? []).sorted { lhs, rhs in
                let lhsStarred = starredSessionIDs.contains(lhs.id)
                let rhsStarred = starredSessionIDs.contains(rhs.id)
                if lhsStarred != rhsStarred { return lhsStarred }
                let lhsDate = lhs.updatedDate ?? .distantPast
                let rhsDate = rhs.updatedDate ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id < rhs.id
            }
            // A hidden folder shown only for a starred session lists no others.
            let showsUnstarred = !hiddenFolders.contains(path)
                || openByProject[path] != nil || dormantByProject[path] != nil || hostedByProject[path] != nil
            var rowActivities: [String: PCodeSessionPane.Activity] = [:]
            if let activityForRow {
                for row in sortedRows.map(PCodeSidebarRow.init) { rowActivities[row.key] = activityForRow(row) }
                for hosted in sortedHosted {
                    let row = PCodeSidebarRow.hosted(hosted)
                    rowActivities[row.key] = activityForRow(row)
                }
                for recent in sortedRecent {
                    let row = PCodeSidebarRow.recent(recent)
                    rowActivities[row.key] = activityForRow(row)
                }
            }
            return PCodeProjectGroup(
                path: path,
                openPanes: sortedOpen,
                dormantSessions: dormantByProject[path] ?? [],
                openRows: sortedRows,
                hostedSessions: sortedHosted,
                recentSessions: sortedRecent,
                remainingRecentCount: showsUnstarred ? remainingRecentCounts[path] ?? 0 : 0,
                starredSessionIDs: starredSessionIDs,
                draftPaneIDs: Set(sortedOpen.filter(isBlankPane).map(\.id)),
                rowActivities: rowActivities,
                isHidden: hiddenFolders.contains(path))
        }
    }

    /// Sidebar groups: active (live) folders above inactive (non-live) folders, each in its stable order.
    var projectGroups: [PCodeProjectGroup] {
        Self.buildProjectGroups(
            panes: panes,
            projectPathForPane: { projectPath(for: $0) },
            history: history,
            detachedHostStatuses: detachedHostStatuses,
            pinnedFolders: pinnedFolders,
            hiddenFolders: hiddenFolders,
            starredSessionIDs: starredSessionIDs,
            remainingRecentCounts: remainingRecentCounts,
            sortDateForPane: { [self] pane in pane.sortDate(saved: info(for: pane)) },
            dormant: dormant.map { historyByID[$0.id] ?? $0 },
            activityForRow: { [self] row in activity(for: row) },
            activeFolderOrder: activeFolderOrder,
            inactiveFolderOrder: inactiveFolderOrder)
    }

    /// Projects offered by the Command Center: current project first, then all known projects.
    var pickerCandidates: [PCodeDirectoryCandidate] {
        let currentProject = selectedPane.map { projectPath(for: $0) }
        let pinnedSet = Set(pinnedFolders).subtracting(hiddenFolders)
        let groups = projectGroups
        var seen: Set<String> = []
        var result: [PCodeDirectoryCandidate] = []
        // Saved sessions per project from the full index (the sidebar shows a slice).
        let openIDs = openSessionIDs
        var recentCounts: [String: Int] = [:]
        var recentOrder: [String] = []
        for info in allHistory where !openIDs.contains(info.id) && detachedHostStatuses[info.id] == nil {
            let path = info.normalizedProjectPath
            if recentCounts[path] == nil { recentOrder.append(path) }
            recentCounts[path, default: 0] += 1
        }

        func append(_ group: PCodeProjectGroup, isCurrent: Bool) {
            guard seen.insert(group.path).inserted else { return }
            result.append(PCodeDirectoryCandidate(
                path: group.path,
                name: group.name,
                abbreviatedPath: group.abbreviatedPath,
                openCount: group.openRows.count + group.hostedSessions.count,
                recentCount: recentCounts[group.path] ?? 0,
                isCurrent: isCurrent,
                isPinned: pinnedSet.contains(group.path),
                isRawPath: false))
        }

        if let currentProject, let currentGroup = groups.first(where: { $0.path == currentProject }) {
            append(currentGroup, isCurrent: true)
        }
        for group in groups {
            append(group, isCurrent: group.path == currentProject)
        }
        // Also offer projects hidden from the sidebar so ⌘⇧N can still find and reopen them.
        for path in recentOrder where seen.insert(path).inserted {
            let last = (path as NSString).lastPathComponent
            result.append(PCodeDirectoryCandidate(
                path: path,
                name: path == Self.normalizePath(NSHomeDirectory()) ? "~" : (last.isEmpty ? path : last),
                abbreviatedPath: Self.abbreviatePath(path),
                openCount: 0,
                recentCount: recentCounts[path] ?? 0,
                isCurrent: currentProject == path,
                isPinned: false,
                isRawPath: false))
        }
        let home = Self.normalizePath(NSHomeDirectory())
        if seen.insert(home).inserted {
            result.append(PCodeDirectoryCandidate(
                path: home,
                name: "~",
                abbreviatedPath: home,
                openCount: 0,
                recentCount: 0,
                isCurrent: currentProject == home,
                isPinned: pinnedSet.contains(home),
                isRawPath: false))
        }
        return result
    }

    func info(for pane: PCodeSessionPane) -> PCodeSessionInfo? {
        guard let id = pane.sessionID else { return nil }
        return historyByID[id]
    }

    /// Only the project launcher retargets a prompt. Sidebar + and ⌘N still open the
    /// destination's own draft, and a follow-up belongs to its existing conversation.
    var pickerDraft: PCodeComposerSession? {
        guard showingDirectoryPicker, let pane = selectedPane, pane.isBlank,
              let composer = pane.composer, !composer.isConductor,
              pane.hasDraft || composer.worktreeChoice != .automatic else { return nil }
        return composer
    }

    /// ⌘N: new session in the current session's project, or open the picker if none is open.
    func newSession(directory: String? = nil, reuseDraft: Bool = true, fromPicker: Bool = false) {
        let dir: String
        if let directory {
            dir = Self.normalizePath(directory)
        } else if let pane = selectedPane {
            dir = projectPath(for: pane)
        } else {
            openDirectoryPicker()
            return
        }
        withDeferredFolderOrderSync {
            hiddenFolders.remove(dir)
            collapsedFolders.remove(dir)
            let source = fromPicker ? pickerDraft : nil
            showingDirectoryPicker = false
            if source != nil, let current = selectedPane, projectPath(for: current) == dir {
                select(current)
                return
            }
            // Never overwrite another project's waiting draft.
            let candidates = panes.map {
                PCodeBlankPane.Candidate(directory: $0.directory, isBlank: $0.isBlank, hasDraft: $0.hasDraft)
            }
            let pane: PCodeSessionPane
            if let index = PCodeBlankPane.reusableIndex(
                in: candidates, directory: dir, allowDraft: reuseDraft && source == nil
            ) {
                pane = panes[index]
                if let destination = pane.composer { source?.moveDraft(to: destination) }
            } else {
                guard let created = makePane(
                    args: ["--host"], directory: dir, projectPath: dir, sessionID: nil, draftSource: source
                ) else { return }
                adopt(created)
                panes.insert(created, at: 0)
                pane = created
                syncWatchedTaskProjects()
            }
            select(pane)
        }
    }

    func openDirectoryPicker() {
        peek.dismiss(restoreFocus: false)
        showingGlobalBrowser = false
        if selectedPane == nil {
            launcherFocusTrigger += 1
            return
        }
        showingDirectoryPicker = true
    }

    func peekTarget(for info: PCodeSessionInfo) -> PCodePeekTarget {
        PCodePeekTarget(
            sessionID: info.id,
            // As its sidebar row is titled: a host still holding the session may have a newer name.
            title: Self.displayTitle(paneTitle: hostStatus(forSession: info.id)?.title ?? "", savedLabel: info.label),
            subtitle: info.worktreeName ?? Self.relativeTime(info.updatedDate),
            directory: info.workspace,
            turnsHint: info.turns,
            updatedDate: info.updatedDate,
            isOpen: false,
            paneID: nil,
            info: info)
    }

    func peekTarget(for hosted: PCodeHostedSession) -> PCodePeekTarget {
        PCodePeekTarget(
            sessionID: hosted.id,
            title: hosted.title,
            subtitle: hosted.info.worktreeName ?? Self.relativeTime(hosted.updatedDate),
            directory: hosted.info.workspace,
            turnsHint: max(hosted.info.turns, hosted.host.turns),
            updatedDate: hosted.updatedDate,
            isOpen: false,
            paneID: nil,
            info: hosted.info)
    }

    /// Whether the workspace window is currently in native fullscreen (no traffic lights in the title bar).
    @Published var isFullScreen = false
    /// Height of the window's titlebar region in points (matches AppKit's traffic-light bar).
    @Published var titlebarHeight: CGFloat = 28
    /// Leading clearance needed in windowed mode to clear the traffic-light buttons.
    @Published var trafficLightClearance: CGFloat = 78

    /// Collapse runs of whitespace and newlines to single spaces, matching `terminal_notify.title`.
    private static func normalizeTitle(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Resolve the best display title for an open pane, preferring live terminal
    /// titles (e.g. after `/rename` or auto-titling) while falling back to the
    /// saved `session.json` label when the terminal still has Ghostty's placeholder
    /// or an OSC 0 120-char truncation prefix of a longer saved label.
    static func displayTitle(paneTitle: String, savedLabel: String?) -> String {
        let normalizedLive = normalizeTitle(paneTitle)
        let isPlaceholder = normalizedLive.isEmpty || normalizedLive == "👻"
        let normalizedSaved = savedLabel.map(normalizeTitle)
        let validSaved = (normalizedSaved?.isEmpty == false) ? normalizedSaved : nil

        if !isPlaceholder {
            // `TabTitle` truncates OSC 0 to 120 Python chars (Unicode scalars); keep the
            // full saved label only when the live title actually hit that 120-char boundary,
            // so `/rename` to a shorter prefix still takes effect immediately.
            if let validSaved,
               validSaved.unicodeScalars.count > 120,
               normalizedLive.unicodeScalars.count >= 120,
               validSaved.hasPrefix(normalizedLive) {
                return validSaved
            }
            return normalizedLive
        }
        return validSaved ?? "New session"
    }

    func displayTitle(for pane: PCodeSessionPane) -> String {
        Self.displayTitle(paneTitle: pane.title, savedLabel: pane.savedLabel(saved: info(for: pane)))
    }

    func projectName(for pane: PCodeSessionPane) -> String {
        let path = projectPath(for: pane)
        if path == Self.normalizePath(NSHomeDirectory()) { return "~" }
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? path : last
    }

    func peekTarget(for pane: PCodeSessionPane) -> PCodePeekTarget {
        let saved = info(for: pane)
        let title = Self.displayTitle(paneTitle: pane.title, savedLabel: pane.savedLabel(saved: saved))
        let responseDate = pane.lastResponseDate(saved: saved)
        return PCodePeekTarget(
            sessionID: pane.sessionID,
            title: title,
            subtitle: Self.sessionSubtitle(worktreeName: saved?.worktreeName ?? pane.worktreeName, updatedDate: responseDate),
            directory: pane.directory,
            turnsHint: saved?.turns,
            updatedDate: responseDate,
            isOpen: true,
            paneID: pane.id,
            info: saved,
            hasTerminalSurface: pane.surface != nil)
    }

    func openPeekTarget(_ target: PCodePeekTarget) {
        if let paneID = target.paneID, let pane = panes.first(where: { $0.id == paneID }) {
            select(pane)
        } else if let info = target.info ?? target.sessionID.flatMap({ historyByID[$0] }) {
            open(info)
        } else {
            peek.dismiss(restoreFocus: false)
        }
    }

    func dismissDirectoryPicker() {
        showingDirectoryPicker = false
        if let pane = selectedPane {
            DispatchQueue.main.async { pane.focusInput() }
        }
    }

    /// Close the topmost window-level popup, for bare Escape and ⌘W. Popups that
    /// own the keyboard (native pickers, overlay terminals) are the caller's to
    /// check first. Returns false when none is open.
    @MainActor
    @discardableResult
    func dismissTopmostPopup() -> Bool {
        if showingQuickAddTask {
            showingQuickAddTask = false
        } else if showingDirectoryPicker {
            dismissDirectoryPicker()
        } else if peek.isShowing {
            peek.dismiss()
        } else if sessionSearchActive && !focusIsTextInput {
            // Session search isn't modal: while a terminal or text field has the
            // keyboard, Escape and ⌘W stay theirs.
            endSessionSearch()
        } else {
            return false
        }
        return true
    }

    /// Whether the keyboard is in a terminal or an editable text view (composer,
    /// browser address bar...), which use Escape themselves.
    @MainActor
    private var focusIsTextInput: Bool {
        guard let responder = window?.firstResponder else { return false }
        if let text = responder as? NSTextView, text.isEditable { return true }
        var view = responder as? NSView
        while let current = view {
            if current is Ghostty.SurfaceView { return true }
            view = current.superview
        }
        return false
    }

    /// Whether a bare Escape belongs to whatever has the keyboard rather than to
    /// `dismissTopmostPopup()`: a sheet, a native picker or overlay terminal with
    /// the keyboard, or a popup whose own Escape clears its query before closing.
    @MainActor
    func escapeHandledByFocusedPopup(in window: NSWindow?) -> Bool {
        // Quick-add sits above the picker and Peek, so it closes first.
        if showingQuickAddTask { return window?.attachedSheet != nil }
        return window?.attachedSheet != nil
            || showingDirectoryPicker
            || peek.isShowing
            || (sessionSearchActive && sessionSearch.fieldFocused)
            || PCode.keyboardPicker(in: window) != nil
            || PCode.keyboardOverlay(in: window) != nil
    }

    /// ⌘O: the selected session's directory in the external editor (Finder when the
    /// editor can't open folders). A focused diff keeps its own ⌘O, the file at the
    /// focused line, since this shortcut can reach the window before that view does.
    @MainActor
    func openSelectedInEditor() {
        if let diff = window?.firstResponder as? PCodeDiffDocumentView,
           diff.onOpenFocusedInEditor?() == true {
            return
        }
        guard !showingDirectoryPicker, !showingQuickAddTask, !isGlobalBrowserFullWidth,
              let pane = selectedPane,
              PCodeExternalEditor.openDirectory(path: pane.directory)
        else {
            NSSound.beep()
            return
        }
    }

    func toggleInactiveFolders() {
        peek.clearHoverAndUnpinned()
        inactiveFoldersExpanded.toggle()
    }

    func toggleCollapsed(_ path: String) {
        peek.clearHoverAndUnpinned()
        let normalized = Self.normalizePath(path)
        if collapsedFolders.contains(normalized) {
            collapsedFolders.remove(normalized)
        } else {
            collapsedFolders.insert(normalized)
            recentLimits[normalized] = nil
        }
    }

    @discardableResult
    func addFolder(_ path: String) -> Bool {
        // A newly added folder may sit behind a symlink created since we last looked.
        PCodePathMemos.invalidateAll()
        let normalized = Self.normalizePath(path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir), isDir.boolValue else { return false }
        withDeferredFolderOrderSync {
            // Place a newly added folder at the top of the inactive section while preserving
            // its slot if already ordered there.
            if !inactiveFolderOrder.contains(normalized) {
                inactiveFolderOrder.insert(normalized, at: 0)
            }
            hiddenFolders.remove(normalized)
            collapsedFolders.remove(normalized)
            if !pinnedFolders.contains(normalized) {
                pinnedFolders.insert(normalized, at: 0)
            }
        }
        syncWatchedTaskProjects()
        return true
    }

    /// Hide a folder from the sidebar. Its dormant rows close first (they drop to
    /// recents, which a hidden folder doesn't list), so nothing idle keeps it showing.
    func removeFolder(_ path: String) {
        peek.clearHoverAndUnpinned()
        let normalized = Self.normalizePath(path)
        // Matched as `buildProjectGroups` lists them.
        closeDormant(ids: Set(dormant.filter { $0.normalizedProjectPath == normalized }.map(\.id)))
        withDeferredFolderOrderSync {
            pinnedFolders.removeAll { $0 == normalized }
            hiddenFolders.insert(normalized)
            activeFolderOrder.removeAll { $0 == normalized }
            inactiveFolderOrder.removeAll { $0 == normalized }
            previouslyActiveFolders.remove(normalized)
            recentLimits[normalized] = nil
        }
    }

    /// Present a native macOS folder chooser (`NSOpenPanel`).
    func browseForFolder(startSession: Bool, onCancel: (() -> Void)? = nil) {
        if let window, window.attachedSheet != nil { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = startSession ? "New Session" : "Add Project"
        panel.message = startSession
            ? "Choose a project folder to start a new pcode session in."
            : "Choose a project folder to add to the sidebar."
        if let current = selectedPane?.directory {
            panel.directoryURL = URL(fileURLWithPath: current)
        }
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url else {
                DispatchQueue.main.async { onCancel?() }
                return
            }
            let path = url.standardizedFileURL.path
            self.addFolder(path)
            if startSession {
                // Next turn so AppKit finishes ordering out the sheet before moving focus to the terminal.
                DispatchQueue.main.async {
                    self.newSession(directory: path, fromPicker: true)
                }
            }
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
    }

    @discardableResult
    func open(_ info: PCodeSessionInfo, select shouldSelect: Bool = true) -> PCodeSessionPane? {
        if let pane = panes.first(where: { $0.sessionID == info.id }) {
            if shouldSelect {
                showingDirectoryPicker = false
                select(pane)
            }
            return pane
        }
        var promoted: PCodePeekPromotion?
        if shouldSelect {
            promoted = peek.promoteToActive(
                paneID: nil,
                sessionID: info.id,
                isTerminalPane: !PCodeNativeComposer.enabled
            )
            showingDirectoryPicker = false
        }
        guard PCode.valid(info.id, length: 1...64) else { return nil }
        let project = info.normalizedProjectPath
        var createdPane: PCodeSessionPane?
        withDeferredFolderOrderSync {
            hiddenFolders.remove(project)
            collapsedFolders.remove(project)
            guard let pane = makePane(
                args: ["--host", "-c", info.id],
                directory: info.workspace,
                projectPath: project,
                sessionID: info.id,
                initialInfo: info
            ) else { return }
            createdPane = pane
            pane.openedLabel = info.label
            adopt(pane)
            releasing[info.id] = nil
            // Append the live pane before dropping the dormant entry so the project never
            // momentarily looks inactive mid-wake.
            panes.append(pane)
            if dormant.contains(where: { $0.id == info.id }) { dormant.removeAll { $0.id == info.id } }
            schedulePresize()
            saveOpen()
            if shouldSelect {
                if let promoted {
                    peekPromotion = PCodePeekPromotion(
                        token: promoted.token,
                        paneID: pane.id,
                        sessionID: info.id,
                        wasLiveCard: promoted.wasLiveCard,
                        wasTerminalPane: promoted.wasTerminalPane
                    )
                    select(pane, preservePeekPromotion: true)
                } else {
                    select(pane)
                }
            }
        }
        return createdPane
    }

    /// Attach a pane to an already-running session host (for example one spawned headless
    /// by Conductor's `start_session`, or opened before history reload indexes a new session).
    @discardableResult
    func openHost(
        hostID: String,
        directory: String,
        projectPath: String? = nil,
        sessionID: String? = nil,
        model: String = "",
        effort: String = "",
        taskID: String? = nil,
        title: String? = nil,
        select shouldSelect: Bool = true
    ) -> PCodeSessionPane? {
        guard PCode.valid(hostID, length: 1...64) else { return nil }
        let cleanSessionID = sessionID.flatMap { $0.isEmpty ? nil : $0 }
        if let existing = panes.first(where: {
            $0.hostID == hostID
                || $0.launchHostID == hostID
                || (cleanSessionID != nil && $0.sessionID == cleanSessionID)
        }) {
            if shouldSelect {
                showingDirectoryPicker = false
                select(existing)
            }
            return existing
        }
        let normalizedDir = Self.normalizePath(directory)
        let resolvedProjectRaw: String
        if let projectPath, !projectPath.isEmpty {
            resolvedProjectRaw = projectPath
        } else {
            resolvedProjectRaw = PCodeTaskStore.resolveMainCheckout(for: normalizedDir)
        }
        let normalizedProject = Self.normalizePath(resolvedProjectRaw)
        let cleanTaskID = taskID.flatMap { $0.isEmpty ? nil : $0 }
        var createdPane: PCodeSessionPane?
        withDeferredFolderOrderSync {
            hiddenFolders.remove(normalizedProject)
            collapsedFolders.remove(normalizedProject)
            showingDirectoryPicker = false
            guard let pane = makePane(
                args: ["--attach", hostID],
                directory: normalizedDir,
                projectPath: normalizedProject,
                sessionID: cleanSessionID,
                existingHostID: hostID,
                taskID: cleanTaskID,
                model: model,
                effort: effort
            ) else { return }
            createdPane = pane
            if let title, !title.isEmpty {
                pane.openedLabel = title
            }
            if let cleanTaskID {
                pane.launchedTaskID = cleanTaskID
            }
            adopt(pane)
            if let cleanSessionID {
                releasing[cleanSessionID] = nil
                if dormant.contains(where: { $0.id == cleanSessionID }) {
                    dormant.removeAll { $0.id == cleanSessionID }
                }
            }
            panes.insert(pane, at: 0)
            schedulePresize()
            saveOpen()
            if shouldSelect {
                select(pane)
            }
            syncWatchedTaskProjects()
            if cleanTaskID != nil {
                taskWatcher.reload(projectPath: normalizedProject)
            }
        }
        return createdPane
    }

    /// Use the same background wake as Peek without selecting the session or stealing
    /// the current pane's focus. A later click supersedes an outstanding host release.
    @MainActor
    func openAlongside(_ row: PCodeSidebarRow) {
        guard selectedPane != nil else { choose(row); return }
        navigationGeneration &+= 1
        peek.dismiss(restoreFocus: false)
        showingGlobalBrowser = false
        showingBoard = false
        pendingSplit = row.sessionID
        func show(_ pane: PCodeSessionPane) {
            pendingSplit = nil
            guard pane.id != selected else { return }
            alongsideID = pane.id
        }
        switch row {
        case .pane(let pane): show(pane)
        case .recent(let info), .dormant(let info):
            openForPeek(peekTarget(for: info), forSplit: true, onReady: show)
        case .hosted(let hosted):
            openForPeek(peekTarget(for: hosted), forSplit: true, onReady: show)
        }
    }

    /// Background opens must not attach to the host a just-hibernated pane is stopping.
    /// Recheck the pid in case a newer release started while we waited.
    private func afterHostRelease(_ sessionID: String, perform: @escaping @MainActor () -> Void) {
        guard let pid = releasing[sessionID], kill(pid, 0) == 0 else {
            releasing[sessionID] = nil
            MainActor.assumeIsolated { perform() }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let deadline = Date().addingTimeInterval(Self.releaseWait)
            while Date() < deadline, kill(pid, 0) == 0 { usleep(50_000) }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.releasing[sessionID] == pid { self.releasing[sessionID] = nil }
                self.afterHostRelease(sessionID, perform: perform)
            }
        }
    }

    /// Open a closed/dormant Peek target in the background (waiting for any releasing host to
    /// finish exiting first, like `wake(_:)`) and invoke `onReady` with the live pane.
    private func openForPeek(
        _ target: PCodePeekTarget,
        forSplit: Bool = false,
        onReady: @escaping (PCodeSessionPane) -> Void
    ) {
        let freshInfo = target.sessionID.flatMap { historyByID[$0] } ?? target.info
        guard let info = freshInfo else { return }
        if let pid = releasing[info.id], kill(pid, 0) == 0 {
            guard !waking.contains(info.id) else { return }
            waking.insert(info.id)
            if !forSplit { peek.engage() }
            let sessionID = info.id
            afterHostRelease(sessionID) { [weak self] in
                guard let self else { return }
                self.waking.remove(sessionID)
                // A click on the row while this waited (`choose`) is answered here:
                // `wake` left the session to this open.
                let key = PCodeUnread.key(sessionID: sessionID, paneID: nil)
                let clicked = self.pendingSelection.rowKey == key
                defer { self.pendingSelection.settle(key) }
                let wanted = forSplit ? self.pendingSplit == sessionID : self.peek.target?.sessionID == sessionID
                guard clicked || wanted else { return }
                let latest = self.historyByID[sessionID] ?? info
                guard let pane = self.open(latest, select: clicked) else { return }
                if !clicked { onReady(pane) }
            }
            return
        }
        releasing[info.id] = nil
        guard let pane = open(info, select: false) else { return }
        onReady(pane)
    }

    /// Wake a closed/dormant/hosted session from Peek without switching `selectedPane`,
    /// promote Peek to that live pane in place, and forward the user's triggering control.
    func wakePeekTarget(_ target: PCodePeekTarget, action: PCodePeekWakeAction) {
        openForPeek(target) { [weak self] pane in
            guard let self else { return }
            if pane.id == self.selected {
                self.peek.dismiss(restoreFocus: false)
            } else {
                self.peek.promoteToLive(self.peekTarget(for: pane))
            }
            guard let composer = pane.composer else { return }
            switch action {
            case .focusEditor:
                DispatchQueue.main.async { composer.focus() }
            case .openModelPicker:
                composer.pendingPopover = .model
            case .openEffortPopover:
                composer.pendingPopover = .effort
            case .openAgentsPopover:
                composer.pendingPopover = .agents
            case .openSandboxPopover:
                composer.pendingPopover = .sandbox
            case .openMCPPopover:
                composer.pendingPopover = .mcp
            case .cycleSendMode:
                composer.cycleSendMode()
                DispatchQueue.main.async { composer.focus() }
            }
        }
    }

    /// Route ⌘L to Conductor when it is focused (or in narrow overlay mode), to the
    /// currently peeked session when Peek is showing, else to the active pane's composer.
    func openModelPickerForActiveOrPeek() {
        guard !showingDirectoryPicker else { return }
        if (isConductorSplitOverlay || isConductorFocused), let composer = conductorPane?.composer {
            composer.openModelPicker()
            return
        }
        guard !isGlobalBrowserFullWidth else { return }
        if let target = peek.target, target.taskTarget == nil {
            if target.isOpen, let paneID = target.paneID,
               let pane = panes.first(where: { $0.id == paneID }),
               let composer = pane.composer {
                peek.engage()
                composer.openModelPicker()
            } else if !target.isOpen {
                wakePeekTarget(target, action: .openModelPicker)
            }
            return
        }
        selectedPane?.composer?.openModelPicker()
    }

    /// Route ⌘⌥N / ⌘⌥P to Conductor when it is focused (or in narrow overlay mode), to the
    /// currently peeked session when Peek is showing, else to the active pane.
    func adjustEffortForActiveOrPeek(_ direction: Int) {
        guard !showingDirectoryPicker else { return }
        if (isConductorSplitOverlay || isConductorFocused), let composer = conductorPane?.composer {
            composer.adjustEffort(direction)
            return
        }
        guard !isGlobalBrowserFullWidth else { return }
        if let target = peek.target, target.taskTarget == nil {
            if target.isOpen, let paneID = target.paneID,
               let pane = panes.first(where: { $0.id == paneID }),
               let composer = pane.composer {
                peek.engage()
                composer.adjustEffort(direction)
            } else if !target.isOpen {
                openForPeek(target) { [weak self] pane in
                    guard let self else { return }
                    if pane.id == self.selected {
                        self.peek.dismiss(restoreFocus: false)
                    } else {
                        self.peek.promoteToLive(self.peekTarget(for: pane))
                    }
                    pane.composer?.adjustEffort(direction)
                }
            }
            return
        }
        selectedPane?.composer?.adjustEffort(direction)
    }

    /// Route ⇧⌘K to Conductor when it is focused (or in narrow overlay mode), to the
    /// currently peeked live session when Peek is showing, else to the active pane's composer.
    func togglePlanForActiveOrPeek() {
        guard !showingDirectoryPicker else { return }
        if (isConductorSplitOverlay || isConductorFocused), let composer = conductorPane?.composer {
            composer.togglePlan()
            return
        }
        guard !isGlobalBrowserFullWidth else { return }
        if let target = peek.target, target.taskTarget == nil {
            if target.isOpen, let paneID = target.paneID,
               let pane = panes.first(where: { $0.id == paneID }),
               let composer = pane.composer, !composer.state.plan.isEmpty {
                peek.engage()
                composer.togglePlan()
            }
            return
        }
        selectedPane?.composer?.togglePlan()
    }

    // MARK: Session Forking

    /// Build a fork target for a saved session info (dormant, hosted, or recent).
    func forkTarget(for info: PCodeSessionInfo) -> PCodeForkTarget {
        let host = hostStatus(forSession: info.id)
        let title = Self.displayTitle(paneTitle: host?.title ?? "", savedLabel: info.label)
        let directory = PCodeForkWorkspaceProbe.resolveExistingDirectory(
            info.workspace,
            fallback: info.normalizedProjectPath
        )
        return PCodeForkTarget(
            sourceSessionID: info.id,
            sourceTitle: title,
            directory: directory,
            projectPath: info.normalizedProjectPath,
            sourceIsWorking: host?.isWorking == true
        )
    }

    /// Fork the session a transcript Peek shows from one of its turns.
    @MainActor
    func presentForkSheet(
        forPeek target: PCodePeekTarget,
        turnID: String,
        turnNumber: Int?,
        promptExcerpt: String
    ) {
        guard let info = target.info ?? target.sessionID.flatMap({ historyByID[$0] }) else {
            NSSound.beep()
            return
        }
        let base = forkTarget(for: info)
        presentForkSheet(PCodeForkTarget(
            sourceSessionID: base.sourceSessionID,
            sourceTitle: base.sourceTitle,
            directory: base.directory,
            projectPath: base.projectPath,
            turnID: turnID,
            turnNumber: turnNumber,
            turnPromptExcerpt: promptExcerpt.isEmpty ? nil : promptExcerpt,
            sourceIsWorking: base.sourceIsWorking))
    }

    /// Build a fork target for an open pane (optionally pinned to a specific turn ID from `/tree`).
    func forkTarget(
        for pane: PCodeSessionPane,
        turnID: String? = nil,
        turnNumber: Int? = nil,
        turnPromptExcerpt: String? = nil
    ) -> PCodeForkTarget? {
        guard let sessionID = pane.sessionID, !sessionID.isEmpty else { return nil }
        let project = projectPath(for: pane)
        let liveWorkspace = info(for: pane)?.workspace ?? pane.directory
        let directory = PCodeForkWorkspaceProbe.resolveExistingDirectory(
            liveWorkspace,
            fallback: PCodeForkWorkspaceProbe.resolveExistingDirectory(pane.directory, fallback: project)
        )
        return PCodeForkTarget(
            sourceSessionID: sessionID,
            sourceTitle: displayTitle(for: pane),
            directory: directory,
            projectPath: project,
            turnID: turnID,
            turnNumber: turnNumber,
            turnPromptExcerpt: turnPromptExcerpt,
            sourceIsWorking: hostStatus(forSession: sessionID)?.isWorking == true
        )
    }

    /// Present the Fork Session sheet for `target`.
    @MainActor
    func presentForkSheet(_ target: PCodeForkTarget) {
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        PCodeForkSheetPresenter.present(
            target: target,
            in: window,
            ghostty: ghostty
        ) { [weak self] request in
            _ = self?.forkSession(request)
        }
    }

    /// Present the Fork Session sheet for the currently selected pane (⌘⇧B / File > Fork Session…).
    @MainActor
    func presentForkSheetForSelectedPane() {
        guard !showingDirectoryPicker, !isGlobalBrowserFullWidth, let pane = selectedPane else { return }
        guard let target = forkTarget(for: pane) else {
            pane.composer?.showToast("Nothing to fork yet: send a message first.")
            return
        }
        presentForkSheet(target)
    }

    /// Spawn a new forked session pane from `request`. Returns the created pane, if any.
    @discardableResult
    func forkSession(_ request: PCodeForkRequest) -> PCodeSessionPane? {
        let target = request.target
        guard PCode.valid(target.sourceSessionID, length: 1...64) else { return nil }
        if request.switchToFork {
            peek.dismiss(restoreFocus: false)
            showingDirectoryPicker = false
        }
        let project = Self.normalizePath(target.projectPath)
        var createdPane: PCodeSessionPane?
        withDeferredFolderOrderSync {
            hiddenFolders.remove(project)
            collapsedFolders.remove(project)
            collapsedForkParents.remove(target.sourceSessionID)
            revealFork(sessionID: target.sourceSessionID)

            let prompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let spawnOptions = PCodeForkSpawnOptions(
                sourceSessionID: target.sourceSessionID,
                turnID: target.turnID,
                worktree: true,
                keepsRunningTurn: !prompt.isEmpty
            )
            if !request.switchToFork && prompt.isEmpty && sidebarSortMode == .byStatus {
                revealActiveFork(sessionID: target.sourceSessionID)
            }
            var args = ["--host", "-c", target.sourceSessionID, "--fork", "--worktree"]
            if let turnID = target.turnID, !turnID.isEmpty {
                args += ["--fork-turn", turnID]
            }
            if !PCodeNativeComposer.enabled, !prompt.isEmpty {
                args += ["--", prompt]
            }
            guard let pane = makePane(
                args: args,
                directory: target.directory,
                projectPath: project,
                sessionID: nil,
                fork: spawnOptions
            ) else { return }
            pane.openedLabel = target.sourceTitle
            adopt(pane)
            panes.append(pane)
            schedulePresize()
            saveOpen()

            if !prompt.isEmpty {
                _ = pane.composer?.submit(prompt)
            }
            if request.switchToFork {
                select(pane)
            } else {
                selectedPane?.composer?.showToast("Forked in background — check the sidebar.")
            }
            createdPane = pane
        }
        return createdPane
    }

    // MARK: Tasks & Board

    var effectiveBoardProjectPath: String {
        if let explicit = boardProjectPath, !explicit.isEmpty {
            return Self.normalizePath(explicit)
        }
        if let pane = selectedPane {
            return projectPath(for: pane)
        }
        if let first = projectGroups.first {
            return first.path
        }
        return ""
    }

    func syncWatchedTaskProjects() {
        var paths = projectGroups.map(\.path)
        if let explicit = boardProjectPath, !explicit.isEmpty {
            paths.append(explicit)
        }
        taskWatcher.setProjects(paths)
        scheduleWatcher.setProjects(projectGroups.map(\.path))
    }

    /// Tasks with a session pane open in `projectPath`, even before the host binds the session.
    /// Terminal panes have no composer, so `launchedTaskID` covers them.
    func startingTaskIDs(in projectPath: String) -> Set<String> {
        let normalized = Self.normalizePath(projectPath)
        var ids = Set<String>()
        for pane in panes where self.projectPath(for: pane) == normalized {
            if let id = pane.launchedTaskID { ids.insert(id) }
            if let id = pane.composer?.pendingTaskID { ids.insert(id) }
        }
        return ids
    }

    func tasks(for projectPath: String) -> [PCodeTask] {
        let normalized = Self.normalizePath(projectPath)
        guard !normalized.isEmpty else { return [] }
        if let cached = tasksByProject[normalized] {
            return cached
        }
        // Never perform synchronous disk I/O inside SwiftUI body: trigger an async watch/load.
        taskWatcher.ensureWatched(normalized)
        return []
    }

    // MARK: Scheduled prompts

    func schedules(for projectPath: String) -> [PCodeSchedule] {
        let normalized = Self.normalizePath(projectPath)
        guard !normalized.isEmpty else { return [] }
        if let cached = schedulesByProject[normalized] {
            return cached
        }
        scheduleWatcher.ensureWatched(normalized)
        return []
    }

    private func schedulesChanged(_ map: [String: [PCodeSchedule]]) {
        guard schedulesByProject != map else { return }
        var titles: [String: String] = [:]
        for schedule in map.values.joined() {
            for id in schedule.runs + [schedule.sessionID] where !id.isEmpty && titles[id] == nil {
                titles[id] = schedule.title
            }
        }
        scheduleTitlesBySession = titles
        schedulesByProject = map
        guard Self.firesSchedules else { return }
        scheduleTicker.update(map)
        archiveSettledScheduleRuns()
    }

    /// The schedule `sessionID` is a run of (or the session a schedule sends to), if any.
    func scheduleTitle(forSession sessionID: String?) -> String? {
        sessionID.flatMap { scheduleTitlesBySession[$0] }
    }

    func isScheduleGroupCollapsed(_ projectPath: String) -> Bool {
        collapsedScheduleFolders.contains(Self.normalizePath(projectPath))
    }

    func toggleScheduleGroupCollapsed(_ projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        if collapsedScheduleFolders.remove(normalized) == nil {
            collapsedScheduleFolders.insert(normalized)
        }
    }

    /// Open the sheet for a new schedule in `projectPath`; `session` makes it one that
    /// sends its prompt to that existing session.
    func presentNewSchedule(projectPath: String, session: (id: String, title: String)? = nil) {
        let normalized = Self.normalizePath(projectPath)
        guard !normalized.isEmpty else { return }
        peek.dismiss(restoreFocus: false)
        editingSchedule = PCodeScheduleEditTarget(
            projectPath: normalized, schedule: nil,
            sessionID: session?.id ?? "", sessionTitle: session?.title ?? "")
    }

    func presentSchedule(_ schedule: PCodeSchedule, projectPath: String) {
        peek.dismiss(restoreFocus: false)
        let title = schedule.sessionID.isEmpty ? "" : (savedSession(schedule.sessionID)?.label ?? "")
        editingSchedule = PCodeScheduleEditTarget(
            projectPath: Self.normalizePath(projectPath), schedule: schedule,
            sessionID: schedule.sessionID, sessionTitle: title)
    }

    /// "Schedule a Prompt…" on a session row.
    func presentNewSchedule(forSession row: PCodeSidebarRow) {
        guard let id = row.sessionID else { return }
        let project: String
        switch row {
        case .pane(let pane): project = projectPath(for: pane)
        case .dormant(let info), .recent(let info): project = info.normalizedProjectPath
        case .hosted(let hosted): project = hosted.info.normalizedProjectPath
        }
        presentNewSchedule(projectPath: project, session: (id, displayTitle(for: row)))
    }

    /// A saved (not archived) session by ID.
    func savedSession(_ sessionID: String) -> PCodeSessionInfo? {
        sessionID.isEmpty ? nil : historyByID[sessionID]
    }

    /// Run `pcode ARGUMENTS` (a `schedules` command) for `projectPath` off the main thread.
    /// The app never writes a schedule file itself; `completion` gets the exit status and output.
    func runScheduleCommand(
        _ arguments: [String], projectPath: String, completion: @escaping (Int32, String) -> Void
    ) {
        let project = Self.normalizePath(projectPath)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let dir = FileManager.default.fileExists(atPath: project) ? project : NSHomeDirectory()
            let result = PCodeNativeCommands.runPcode(arguments, directory: dir)
            DispatchQueue.main.async {
                self?.scheduleWatcher.reload(projectPath: project)
                completion(result.status, result.output)
            }
        }
    }

    /// A one-word schedule command from a row's menu: `pause`, `resume`, `delete`, or `run` (now).
    func scheduleAction(_ verb: String, schedule: PCodeSchedule, projectPath: String) {
        let project = Self.normalizePath(projectPath)
        var arguments = ["schedules", verb, schedule.id]
        if verb == "run" { arguments.append("--detach") }
        runScheduleCommand(arguments + ["-C", project], projectPath: project) { [weak self] status, output in
            guard status != 0, let self else { return }
            let alert = NSAlert()
            alert.messageText = "Could not \(verb) “\(schedule.title)”"
            alert.informativeText = PCodeScheduleStore.failureReason(output)
            if let window = self.alertWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
        }
    }

    func confirmDeleteSchedule(_ schedule: PCodeSchedule, projectPath: String) {
        let alert = NSAlert()
        alert.messageText = "Delete the schedule “\(schedule.title)”?"
        alert.informativeText = "It stops running. The sessions it already started are kept."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            if self?.editingSchedule?.schedule?.id == schedule.id { self?.editingSchedule = nil }
            self?.scheduleAction("delete", schedule: schedule, projectPath: projectPath)
        }
        if let window = alertWindow {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    /// Keep each schedule's newest runs in the sidebar and archive the older ones, the way
    /// "Archive Session" does. Only a run that is closed and settled goes: never one that is
    /// open, hosted, working, unread, failed, flagged for attention, or pinned.
    private func archiveSettledScheduleRuns() {
        let old = PCodeScheduleStore.runsToArchive(Array(schedulesByProject.values.joined())) { id in
            guard !archivedScheduleRuns.contains(id), let info = historyByID[id], !info.isArchived else { return false }
            if panes.contains(where: { $0.sessionID == id }) || dormant.contains(where: { $0.id == id }) { return false }
            if allHostStatuses[id] != nil || hostedAtLastLoad.contains(id) || lockedRunningIDs.contains(id) { return false }
            if unseenIDs.contains(id) || sessionAttention[id] != nil || starredSessionIDs.contains(id) { return false }
            let status = statusResolution(for: .recent(info))
            return status.activity == .idle && !status.hasUnderlyingFailure
        }
        for id in old {
            archivedScheduleRuns.insert(id)
            runSessionCommand(.archive, id: id, quiet: true)
        }
    }

    /// Sidebar Backlog sections start collapsed; only folders the user opened are tracked.
    func isBacklogCollapsed(_ projectPath: String) -> Bool {
        !expandedBacklogFolders.contains(Self.normalizePath(projectPath))
    }

    func toggleBacklogCollapsed(_ projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        if expandedBacklogFolders.remove(normalized) != nil {
            return
        }
        expandedBacklogFolders.insert(normalized)
    }

    func toggleBoard(for projectPath: String? = nil) {
        if showingBoard {
            if let projectPath, Self.normalizePath(projectPath) != effectiveBoardProjectPath {
                openBoard(for: projectPath)
            } else {
                closeBoard()
            }
        } else {
            openBoard(for: projectPath ?? effectiveBoardProjectPath)
        }
    }

    func openBoard(for projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        if !showingBoard || normalized != effectiveBoardProjectPath {
            leaveNavigationLocation()
            if !showingBoard { boardSearch = "" }
        }
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        showingGlobalBrowser = false
        if !normalized.isEmpty {
            boardProjectPath = normalized
            taskWatcher.reload(projectPath: normalized)
        }
        syncWatchedTaskProjects()
        showingBoard = true
    }

    func closeBoard() {
        if showingBoard && MainActor.assumeIsolated({ PCodeTaskBoardVisibility.shared.enabled }) {
            leaveNavigationLocation()
        }
        showingBoard = false
    }

    func openQuickAddTask(for projectPath: String? = nil) {
        let target = projectPath.map(Self.normalizePath) ?? effectiveBoardProjectPath
        let resolved = target.isEmpty ? Self.normalizePath(NSHomeDirectory()) : target
        quickAddProjectPath = resolved
        showingQuickAddTask = true
    }

    @discardableResult
    func addTask(
        title: String,
        body: String = "",
        blockedBy: [String] = [],
        model: String = "",
        projectPath: String
    ) -> PCodeTask? {
        let normalized = Self.normalizePath(projectPath)
        guard let created = try? PCodeTaskStore.create(
            projectPath: normalized,
            title: title,
            body: body,
            blockedBy: blockedBy,
            model: model
        ) else {
            return nil
        }
        taskWatcher.reload(projectPath: normalized)
        return created
    }

    @discardableResult
    func saveTask(_ task: PCodeTask, projectPath: String) -> PCodeTask? {
        let normalized = Self.normalizePath(projectPath)
        let saved = try? PCodeTaskStore.save(task, projectPath: normalized)
        taskWatcher.reload(projectPath: normalized)
        return saved
    }

    /// Saves a task's launch options as soon as they're picked, so the Peek, the task
    /// popup and the board all show the same model and effort.
    func setTaskLaunchOptions(model: String, effort: String, id: String, projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        guard var latest = PCodeTaskStore.get(id: id, projectPath: normalized),
              latest.model != model || latest.effort != effort else { return }
        latest.model = model
        latest.effort = effort
        _ = saveTask(latest, projectPath: normalized)
    }

    func setTaskDone(_ done: Bool, id: String, projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        guard let saved = try? PCodeTaskStore.setDone(done, id: id, projectPath: normalized) else { return }
        var decisions = PCodeBoardDecision.load(normalized)
        decisions["task:\(id)"] = done || saved.sessionID.isEmpty ? nil : PCodeBoardDecision(sessionID: saved.sessionID, date: Date(), reason: "")
        saveBoardDecisions(decisions, project: normalized)
        taskWatcher.reload(projectPath: normalized)
    }

    func deleteTask(id: String, projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        PCodeTaskStore.delete(id: id, projectPath: normalized)
        taskWatcher.reload(projectPath: normalized)
    }

    func moveTask(id: String, projectPath: String, to column: PCodeTaskColumn) {
        let normalized = Self.normalizePath(projectPath)
        let all = tasks(for: normalized)
        guard let task = all.first(where: { $0.id == id }) else { return }
        switch column {
        case .backlog:
            guard task.sessionID.isEmpty, task.done else { return }
            setTaskDone(false, id: id, projectPath: normalized)
        case .running:
            guard task.sessionID.isEmpty, !task.done else { return }
            let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let blockers = PCodeTaskBoard.activeBlockers(for: task, in: byID)
            if !blockers.isEmpty {
                selectedPane?.composer?.showToast("Blocked by: \(blockers.map(\.title).joined(separator: ", "))")
                return
            }
            startTask(task, projectPath: normalized, switchToSession: false)
        case .needsYou:
            break
        case .done:
            setTaskDone(true, id: id, projectPath: normalized)
        }
    }

    @discardableResult
    /// Starts `task` in a new session. `addingPrompt` is appended to the task's body first, so
    /// the card keeps a record of everything the session was told; only once every check
    /// below passes, so a refused start leaves the card as it was.
    func startTask(
        _ task: PCodeTask,
        projectPath: String,
        switchToSession: Bool = true,
        addingPrompt: String = ""
    ) -> PCodeSessionPane? {
        let normalized = Self.normalizePath(projectPath)
        // Re-read from disk so we never double-start a card that was already claimed or started.
        var latest = PCodeTaskStore.get(id: task.id, projectPath: normalized) ?? task
        let all = tasks(for: normalized)
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let blockers = PCodeTaskBoard.activeBlockers(for: latest, in: byID)
        guard blockers.isEmpty else {
            selectedPane?.composer?.showToast("Blocked by: \(blockers.map(\.title).joined(separator: ", "))")
            return nil
        }
        if panes.contains(where: { $0.launchedTaskID == latest.id || $0.composer?.pendingTaskID == latest.id }) {
            selectedPane?.composer?.showToast("Task \(latest.id) is already starting.")
            return nil
        }
        guard latest.sessionID.isEmpty, !latest.done else {
            if !latest.sessionID.isEmpty {
                _ = openSessionByID(latest.sessionID)
            }
            return nil
        }
        if PCodeTaskStore.isClaimed(id: latest.id, projectPath: normalized) {
            selectedPane?.composer?.showToast("Task \(latest.id) is already being started by another process.")
            return nil
        }
        let addition = addingPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !addition.isEmpty {
            let body = latest.body.trimmingCharacters(in: .whitespacesAndNewlines)
            latest.body = body.isEmpty ? addition : "\(body)\n\n\(addition)"
            guard let saved = saveTask(latest, projectPath: normalized) else {
                selectedPane?.composer?.showToast("Could not save task \(latest.id).")
                return nil
            }
            latest = saved
        }
        hiddenFolders.remove(normalized)
        collapsedFolders.remove(normalized)
        showingDirectoryPicker = false

        var args = ["--host", "--task", latest.id]
        if !PCodeNativeComposer.enabled, !latest.promptText.isEmpty {
            args += ["--", latest.promptText]
        }
        guard let pane = makePane(
            args: args,
            directory: normalized,
            projectPath: normalized,
            sessionID: nil,
            taskID: latest.id,
            model: latest.model,
            effort: latest.effort
        ) else { return nil }
        pane.openedLabel = latest.title
        pane.launchedTaskID = latest.id
        pane.launchGlideTaskID = latest.id
        adopt(pane)
        // One animated transaction: the backlog row leaves as the session row arrives, so the
        // shared `matchedGeometryEffect` id glides the row into its session slot.
        withAnimation(PCodeSidebarMotion.taskLaunchAnimation) {
            panes.insert(pane, at: 0)
        }
        // Drop the shared id once the glide has landed. No redraw needed: the next render
        // (e.g. a section move) reads the cleared value.
        DispatchQueue.main.asyncAfter(deadline: .now() + PCodeMotion.scaled(0.5)) { [weak pane] in
            pane?.launchGlideTaskID = nil
        }
        schedulePresize()
        saveOpen()
        if !latest.promptText.isEmpty {
            // Literal prompt submission: never treat leading `/` or `!` as a slash/shell command.
            _ = pane.composer?.submitPrompt(latest.promptText)
        }
        if switchToSession {
            select(pane)
        }
        syncWatchedTaskProjects()
        return pane
    }

    func takeTask(_ task: PCodeTask, in pane: PCodeSessionPane) {
        let project = projectPath(for: pane)
        let latest = PCodeTaskStore.get(id: task.id, projectPath: project) ?? task
        let all = tasks(for: project)
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let blockers = PCodeTaskBoard.activeBlockers(for: latest, in: byID)
        guard blockers.isEmpty else {
            pane.composer?.showToast("Blocked by: \(blockers.map(\.title).joined(separator: ", "))")
            return
        }
        guard latest.sessionID.isEmpty, !latest.done else {
            pane.composer?.showToast("Task \(latest.id) is already started or done.")
            return
        }
        if PCodeTaskStore.isClaimed(id: latest.id, projectPath: project) {
            pane.composer?.showToast("Task \(latest.id) is already being started by another process.")
            return
        }
        guard let composer = pane.composer else {
            return
        }
        if let sid = pane.sessionID, !sid.isEmpty {
            _ = try? PCodeTaskStore.bindSession(sid, id: latest.id, projectPath: project)
            taskWatcher.reload(projectPath: project)
        } else {
            pendingTakenTasks[pane.id, default: []].append((project: project, taskID: latest.id))
        }
        select(pane)
        if !latest.promptText.isEmpty {
            _ = composer.submitPrompt(latest.promptText)
        }
    }

    @discardableResult
    func openSessionByID(_ sessionID: String) -> PCodeSessionPane? {
        let needle = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        if let pane = panes.first(where: { $0.sessionID == needle || ($0.sessionID?.hasPrefix(needle) ?? false) }) {
            select(pane)
            return pane
        }
        if let info = historyByID[needle] ?? allHistory.first(where: { $0.id == needle || $0.id.hasPrefix(needle) }) {
            open(info, select: true)
            return panes.first(where: { $0.sessionID == info.id })
        }
        selectedPane?.composer?.showToast("Session \(String(needle.prefix(8))) not found.")
        return nil
    }

    @discardableResult
    func openBoardCard(_ card: PCodeBoardCard) -> PCodeSessionPane? {
        if let paneID = card.session?.paneID, let pane = panes.first(where: { $0.id == paneID }) {
            select(pane)
            return pane
        }
        if let sid = card.sessionID {
            return openSessionByID(sid)
        }
        return nil
    }

    func mergeBoardCard(_ card: PCodeBoardCard) {
        guard let targetSessionID = card.sessionID, !targetSessionID.isEmpty,
              let pane = openBoardCard(card),
              pane.sessionID == targetSessionID
        else {
            selectedPane?.composer?.showToast("Could not open the session for this card to merge.")
            return
        }
        // Use `sendSessionCommand` so an open `/btw` drawer never intercepts `/worktree finish`.
        DispatchQueue.main.async {
            pane.composer?.sendSessionCommand("/worktree finish")
        }
    }

    /// Re-lock dependent tasks when a session starts another turn, even off the board.
    private func reopenBoardTasks(sessionID: String) {
        boardCheckedAt.removeValue(forKey: sessionID)
        for (project, tasks) in tasksByProject {
            let linked = tasks.filter { $0.sessionID == sessionID && !$0.archived && $0.done }
            guard !linked.isEmpty else { continue }
            var decisions = PCodeBoardDecision.load(project)
            for task in linked {
                let key = "task:\(task.id)"
                guard let decision = decisions[key], decision.sessionID == sessionID, !decision.reason.isEmpty,
                      updateBoardTask(task, done: false, project: project) else { continue }
                decisions.removeValue(forKey: key)
                saveBoardDecisions(decisions, project: project)
            }
        }
    }

    private func saveBoardDecisions(_ decisions: [String: PCodeBoardDecision], project: String) {
        guard let data = try? JSONEncoder().encode(decisions) else { return }
        UserDefaults.standard.set(data, forKey: PCodeBoardDecision.key(project))
        objectWillChange.send()
    }

    func setSessionDone(_ done: Bool, card: PCodeBoardCard, project: String) {
        guard let sid = card.sessionID, card.task == nil else { return }
        var decisions = PCodeBoardDecision.load(project)
        decisions[card.id] = PCodeBoardDecision(sessionID: sid, date: Date(), reason: done ? "Marked done" : "")
        saveBoardDecisions(decisions, project: project)
    }

    /// Called only while the board is visible. Rotate bounded batches, oldest probe first.
    /// Never run Git or read transcripts during SwiftUI body evaluation.
    func refreshBoardCompletion(project: String) {
        guard !project.isEmpty, tasksByProject[project] != nil, !boardProbes.contains(project) else { return }
        let columns = boardColumns(for: project)
        let policy = PCodeCompletionPolicy.load(project: project)
        let changed = boardProbePolicies[project] != policy
        boardProbePolicies[project] = policy
        var decisions = PCodeBoardDecision.load(project)
        var candidates: [PCodeBoardCard] = []
        let now = Date()
        for card in (columns[.running] ?? []) + (columns[.needsYou] ?? []) {
            guard let session = card.session else { continue }
            if let previous = decisions[card.id] {
                if previous.applies(to: session) && session.canAutoComplete { continue }
                if let task = card.task, task.done, previous.sessionID == session.sessionID {
                    guard updateBoardTask(task, done: false, project: project) else { continue }
                }
                decisions.removeValue(forKey: card.id)
            }
            guard policy.requirement != .manual, session.canAutoComplete, !card.isBlocked, card.task?.done != true else { continue }
            let last = boardCheckedAt[session.sessionID] ?? .distantPast
            if changed || last < (session.updatedDate ?? .distantPast) || now.timeIntervalSince(last) >= 60 {
                candidates.append(card)
            }
        }
        if decisions != PCodeBoardDecision.load(project) { saveBoardDecisions(decisions, project: project) }
        guard !candidates.isEmpty, let data = try? JSONEncoder().encode(policy) else { return }
        candidates.sort { (boardCheckedAt[$0.sessionID ?? ""] ?? .distantPast) < (boardCheckedAt[$1.sessionID ?? ""] ?? .distantPast) }
        let batch = Array(candidates.prefix(24))
        let ids = batch.compactMap(\.sessionID)
        let args = ["--board-completion", project, String(decoding: data, as: UTF8.self)] + ids
        boardProbes.insert(project)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = PCodeNativeCommands.runPcode(args, directory: project, timeout: 45)
            let rows = result.output.split(separator: "\n").compactMap {
                try? JSONDecoder().decode([String: String].self, from: Data($0.utf8))
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.boardProbes.remove(project)
                guard result.status == 0, PCodeCompletionPolicy.load(project: project) == policy else { return }
                var decisions = PCodeBoardDecision.load(project)
                let current = self.boardColumns(for: project)[.needsYou] ?? []
                for card in batch {
                    guard let sid = card.sessionID, let reason = rows.lazy.compactMap({ $0[sid] }).first else { continue }
                    self.boardCheckedAt[sid] = now
                    // A turn, manual decision or edit while the probe ran invalidates its answer.
                    guard !reason.isEmpty, decisions[card.id] == nil, current.contains(card) else { continue }
                    if let task = card.task, !self.updateBoardTask(task, done: true, project: project) { continue }
                    decisions[card.id] = PCodeBoardDecision(sessionID: sid, date: now, reason: reason)
                }
                if decisions != PCodeBoardDecision.load(project) { self.saveBoardDecisions(decisions, project: project) }
            }
        }
    }

    private func updateBoardTask(_ task: PCodeTask, done: Bool, project: String) -> Bool {
        guard PCodeTaskStore.get(id: task.id, projectPath: project) == task,
              (try? PCodeTaskStore.setDone(done, id: task.id, projectPath: project)) != nil else { return false }
        taskWatcher.reload(projectPath: project)
        return true
    }

    func boardColumns(for projectPath: String) -> [PCodeTaskColumn: [PCodeBoardCard]] {
        let normalized = Self.normalizePath(projectPath)
        guard !normalized.isEmpty else {
            return Dictionary(uniqueKeysWithValues: PCodeTaskColumn.allCases.map { ($0, []) })
        }
        let projectTasks = tasks(for: normalized)
        var snapshots: [PCodeBoardSessionSnapshot] = []
        var seenSessionIDs = Set<String>()

        for pane in panes where self.projectPath(for: pane) == normalized {
            guard let sid = pane.sessionID, !sid.isEmpty else { continue }
            seenSessionIDs.insert(sid)
            let saved = info(for: pane)
            let resolution = statusResolution(for: .pane(pane))
            let plan = pane.composer?.state.plan ?? []
            let planCount = PCodePlanProgress.count(plan)
            let headline = PCodePlanProgress.headline(plan)
            snapshots.append(PCodeBoardSessionSnapshot(
                sessionID: sid,
                paneID: pane.id,
                title: displayTitle(for: pane),
                activity: resolution.activity,
                failureReason: resolution.failureReason,
                isUnread: isUnread(.pane(pane)),
                isOpenPane: true,
                isHosted: pane.hostStatus != nil,
                worktreeName: saved?.worktreeName ?? pane.worktreeName,
                planCompleted: planCount.completed,
                planTotal: planCount.total,
                planHeadline: headline,
                updatedDate: pane.lastResponseDate(saved: saved),
                attention: attention(for: sid)
            ))
        }

        if let group = projectGroups.first(where: { $0.path == normalized }) {
            for hosted in group.hostedSessions where seenSessionIDs.insert(hosted.info.id).inserted {
                let resolution = statusResolution(for: .hosted(hosted))
                snapshots.append(PCodeBoardSessionSnapshot(
                    sessionID: hosted.info.id,
                    paneID: nil,
                    title: hosted.title,
                    activity: resolution.activity,
                    failureReason: resolution.failureReason,
                    isUnread: isUnread(.hosted(hosted)),
                    isOpenPane: false,
                    isHosted: true,
                    worktreeName: hosted.info.worktreeName,
                    planCompleted: 0,
                    planTotal: 0,
                    planHeadline: nil,
                    updatedDate: hosted.updatedDate,
                    attention: attention(for: hosted.info.id)
                ))
            }
            for saved in group.recentSessions where seenSessionIDs.insert(saved.id).inserted {
                let resolution = statusResolution(for: .recent(saved))
                snapshots.append(PCodeBoardSessionSnapshot(
                    sessionID: saved.id,
                    paneID: nil,
                    title: saved.label,
                    activity: resolution.activity,
                    failureReason: resolution.failureReason,
                    isUnread: isUnread(.recent(saved)),
                    isOpenPane: false,
                    isHosted: false,
                    worktreeName: saved.worktreeName,
                    planCompleted: 0,
                    planTotal: 0,
                    planHeadline: nil,
                    updatedDate: saved.updatedDate,
                    attention: attention(for: saved.id)
                ))
            }
        }

        let decisions = PCodeBoardDecision.load(normalized)
        let referencedIDs = Set(projectTasks.map(\.sessionID).filter { !$0.isEmpty }).union(decisions.values.map(\.sessionID))
        for sid in referencedIDs where seenSessionIDs.insert(sid).inserted {
            if let saved = historyByID[sid] ?? allHistory.first(where: { $0.id == sid }) {
                let resolution = statusResolution(for: .recent(saved))
                snapshots.append(PCodeBoardSessionSnapshot(
                    sessionID: saved.id,
                    paneID: nil,
                    title: saved.label,
                    activity: resolution.activity,
                    failureReason: resolution.failureReason,
                    isUnread: isUnread(.recent(saved)),
                    isOpenPane: false,
                    isHosted: allHostStatuses[saved.id] != nil,
                    worktreeName: saved.worktreeName,
                    planCompleted: 0,
                    planTotal: 0,
                    planHeadline: nil,
                    updatedDate: saved.updatedDate,
                    attention: attention(for: saved.id)
                ))
            }
        }

        let startingIDs = startingTaskIDs(in: normalized)
        return PCodeTaskBoard.buildColumns(tasks: projectTasks, sessions: snapshots, startingTaskIDs: startingIDs, decisions: decisions)
    }

    // MARK: Path & time helpers

    /// Memoized (see `PCodePathMemo`): `standardizingPath` stats the disk, and the
    /// sidebar normalizes every folder on each recompute.
    static func normalizePath(_ path: String) -> String {
        PCodePathMemos.workspacePaths(path)
    }

    static func uncachedNormalizePath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        if standardized.count > 1, standardized.hasSuffix("/") {
            return String(standardized.dropLast())
        }
        return standardized
    }

    static func abbreviatePath(_ path: String) -> String {
        let home = normalizePath(NSHomeDirectory())
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private static let isoWithFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let isoBasic: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func parseISO8601(_ iso: String) -> Date? {
        isoWithFractional.date(from: iso) ?? isoBasic.date(from: iso)
    }

    static func relativeTime(_ date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        if seconds < 86_400 * 14 { return "\(seconds / 86_400)d" }
        return "\(seconds / (86_400 * 7))w"
    }

    /// A row's metadata string: folder name (in the unread flat list) and how long ago it last answered.
    /// Worktree names are omitted from the sidebar to keep room for titles and status icons;
    /// the active worktree stays visible in the top titlebar.
    static func sessionSubtitle(
        folderName: String? = nil, worktreeName: String? = nil, updatedDate: Date?, now: Date = Date()
    ) -> String? {
        let parts = [folderName, relativeTime(updatedDate, now: now)]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Sidebar actions

    static func reveal(_ directory: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: directory)])
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Delete a session for good, after asking (the Archived Sessions sheet offers it).
    func confirmDelete(info: PCodeSessionInfo) {
        confirm("Delete “\(info.label)” permanently?") { [weak self] in
            guard let self else { return }
            let wasDormant = self.dormant.contains { $0.id == info.id }
            if wasDormant { self.closeDormant(info.id) }
            // A hibernating host may still be letting go of it.
            self.runSessionCommand(.delete, id: info.id, retries: wasDormant ? 10 : 0)
        }
    }

    /// Archive a closed (recent or dormant) session at once: it is reversible
    /// from the Archived Sessions sheet, so nothing asks first.
    func archive(info: PCodeSessionInfo) {
        let wasDormant = dormant.contains { $0.id == info.id }
        if wasDormant { closeDormant(info.id) }
        // A hibernating host may still be letting go of it.
        runSessionCommand(.archive, id: info.id, retries: wasDormant ? 10 : 0)
    }

    /// Close an open pane, ending pcode in it, then archive its session. Only a
    /// pane mid-turn asks first: one click would otherwise end a running agent.
    func archive(pane: PCodeSessionPane) {
        guard let id = pane.sessionID else { return }
        let go: () -> Void = { [weak self, weak pane] in
            guard let self, let pane else { return }
            self.close(pane)
            // pcode lets go of the session a moment after its terminal closes.
            self.runSessionCommand(.archive, id: id, retries: 10)
        }
        guard pane.activity == .running else { return go() }
        let alert = NSAlert()
        alert.messageText = "Archive “\(displayTitle(for: pane))”?"
        alert.informativeText = "It is still running. Archiving closes it first, stopping pcode in it."
        alert.addButton(withTitle: "Archive")
        alert.addButton(withTitle: "Cancel")
        guard let window = alertWindow else { return }
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { go() } }
    }

    /// Put an archived session back in the sidebar.
    func restore(info: PCodeSessionInfo) {
        archivedScheduleRuns.insert(info.id)
        runSessionCommand(.unarchive, id: info.id)
    }

    /// Show the Archived Sessions sheet.
    func presentArchivedSessions() {
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        // Next tick, once anything being dismissed has gone.
        DispatchQueue.main.async { self.showingArchivedSessions = true }
        reloadHistory()
    }

    // MARK: Dormant sessions (lazy restore, hibernation)

    /// The live host entry for `sessionID`, if any (a dormant session's host may still be stopping).
    func hostStatus(forSession sessionID: String) -> PCodeHostStatus? {
        allHostStatuses[sessionID]
    }

    /// Start a dormant session in a pane and show it.
    func wake(_ sessionID: String) {
        guard let info = dormant.first(where: { $0.id == sessionID }), !waking.contains(sessionID) else { return }
        // Hibernated moments ago, its host may still be on its way out: a pane
        // would attach to it just before it goes. Wait for it, briefly, first.
        guard let pid = releasing[sessionID], kill(pid, 0) == 0 else {
            releasing[sessionID] = nil
            open(historyByID[sessionID] ?? info)
            return
        }
        waking.insert(sessionID)
        if peek.target?.matches(paneID: nil, sessionID: sessionID) == true {
            peek.engage()
        }
        afterHostRelease(sessionID) { [weak self] in
            guard let self else { return }
            self.waking.remove(sessionID)
            defer { self.pendingSelection.settle(PCodeUnread.key(sessionID: sessionID, paneID: nil)) }
            guard let info = self.dormant.first(where: { $0.id == sessionID }) else { return }
            self.open(self.historyByID[sessionID] ?? info)
        }
    }

    /// Sessions this app hibernated, by the pid of the host still letting go of each.
    private var releasing: [String: Int32] = [:]
    /// Dormant sessions waiting for that host to go before they start (`wake`).
    private var waking: Set<String> = []
    /// The pane the peek last showed, stamped as shown when the peek moves off it.
    private var lastPeekedPaneID: UUID?
    /// How long `wake` waits for a releasing host; a released host closes in a second or two.
    private static let releaseWait: TimeInterval = 10

    // MARK: Open-session expiry

    /// "Open" is the working set, not everything ever opened: a dormant session left
    /// untouched this long closes to recents (`sweepExpiredOpen`).
    static let openIdleExpiry: TimeInterval = 3 * 86_400
    /// The same for one that still wants attention: an unread response, or left running.
    static let openAttentionExpiry: TimeInterval = 14 * 86_400

    /// Which of `candidates` (dormant sessions) have expired: none of the user's
    /// touches (`touched`) nor the session's own activity (`updated`) is recent enough.
    static func expiredOpenIDs(
        _ candidates: [PCodeSessionInfo], touched: [String: Date], unseen: Set<String>, now: Date
    ) -> Set<String> {
        Set(candidates.filter { info in
            let last = max(touched[info.id] ?? .distantPast, info.updatedDate ?? .distantPast)
            let wantsAttention = unseen.contains(info.id) || info.status == "running"
            return now.timeIntervalSince(last) > (wantsAttention ? openAttentionExpiry : openIdleExpiry)
        }.map(\.id))
    }

    /// Record that the user has `pane`'s session on screen (selected or peeked), as of
    /// `lastShownAt`. Only called when it really is shown: a pane's `lastShownAt` also
    /// starts at its creation, which is no sign the user looked.
    private func noteShown(_ pane: PCodeSessionPane?) {
        guard let pane, let id = pane.sessionID else { return }
        // Minute resolution: the reconcile tick calls this every few seconds.
        if pane.lastShownAt.timeIntervalSince(openTouched[id] ?? .distantPast) >= 60 {
            openTouched[id] = pane.lastShownAt
        }
    }

    /// Close expired dormant sessions to recents. Called as the window leaves the
    /// screen (`syncOcclusion`), so no row vanishes under the user; launch does the
    /// same in `reopen`.
    func sweepExpiredOpen(now: Date = Date()) {
        guard hasRestored, !restoring, !restarting else { return }
        let peeked = peek.target?.sessionID
        let candidates = dormant.filter { $0.id != peeked && releasing[$0.id] == nil && !waking.contains($0.id) }
        let expired = Self.expiredOpenIDs(
            candidates.map { historyByID[$0.id] ?? $0 }, touched: openTouched, unseen: unseenIDs, now: now)
        if !expired.isEmpty {
            NSLog("pcode: closed %d expired open session(s) to recents", expired.count)
            closeDormant(ids: expired)
        }
    }

    /// Close a dormant session: it drops back to the recent list. Its host, if
    /// one is still letting go after hibernating, is stopped as `close` would.
    func closeDormant(_ sessionID: String) {
        closeDormant(ids: [sessionID])
    }

    /// Close several dormant sessions at once, saving and reloading once.
    private func closeDormant(ids: Set<String>) {
        let closing = ids.filter { id in dormant.contains { $0.id == id } }
        guard !closing.isEmpty else { return }
        dormant.removeAll { closing.contains($0.id) }
        for id in closing { peek.clearHover(sessionID: id) }
        openTouched = openTouched.filter { !closing.contains($0.key) }
        // As `stopHost` does per session, in one pass over the host records.
        for entry in PCodeSessionInfo.liveHostEntries() where closing.contains(entry.sessionID) {
            kill(entry.pid, SIGTERM)
        }
        saveOpen()
        reloadHistory()
    }

    private func confirm(_ message: String, detail: String? = nil, then action: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = [detail, "Its transcript and history are removed. This can't be undone."]
            .compactMap { $0 }.joined(separator: " ")
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard let window = alertWindow else { return }
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { action() } }
    }

    /// Where an alert goes: over a sheet that is up (the Archived Sessions
    /// sheet), else the workspace window.
    private var alertWindow: NSWindow? { window?.attachedSheet ?? window }

    /// `pcode --delete-session`/`--archive-session`/`--unarchive-session <id>`,
    /// each refusing a session still open in a process: retried while one is
    /// letting go of it.
    /// `quiet` is for housekeeping nobody asked for: a failure is not put in front of the user.
    private func runSessionCommand(
        _ action: PCodeSessionCommand, id: String, retries: Int = 0, quiet: Bool = false
    ) {
        guard PCode.valid(id, length: 1...64) else { return }
        let command = "\(PCodeWorkspaceMode.command) \(action.flag) \(PCode.shellQuoted(id))"
        let shell = PCodeWorkspaceMode.loginShell
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            // A login shell, as the session terminals get: `pcode` is on its PATH.
            process.arguments = ["-l", "-c", command]
            let errors = Pipe()
            process.standardError = errors
            process.standardOutput = FileHandle.nullDevice
            var status: Int32 = -1
            if (try? process.run()) != nil {
                process.waitUntilExit()
                status = process.terminationStatus
            }
            let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                guard let self else { return }
                if status != 0, retries > 0, message.contains("open in another process") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.runSessionCommand(action, id: id, retries: retries - 1, quiet: quiet)
                    }
                    return
                }
                if status == 0, action != .unarchive {
                    self.unseenIDs.remove(id)
                    // An archived session keeps its star for when it is restored.
                    if action == .delete { self.starredSessionIDs.remove(id) }
                    self.peek.clearHover(sessionID: id)
                }
                self.reloadHistory()
                guard status != 0, !quiet else { return }
                let alert = NSAlert()
                alert.messageText = action.failureTitle
                alert.informativeText = message.isEmpty ? "pcode exited with status \(status)." : message
                if let window = self.alertWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
            }
        }
    }

    /// Tell each terminal's renderer whether it is on screen, as Ghostty's own
    /// windows do: a hidden session must not keep drawing frames that
    /// compete with the one being watched.
    func syncOcclusion() {
        let nextActivityState: PCodeWindowActivityState = {
            guard windowVisible() else { return .hidden }
            if let window {
                return MainActor.assumeIsolated {
                    PCodeWindowActivityState.current(for: window)
                }
            }
            return .active
        }()
        let wasVisible = windowVisibility.onScreen
        windowVisibility.update(activityState: nextActivityState)
        let isVisible = nextActivityState.isVisible
        if wasVisible && !isVisible {
            // Out of sight: stale open rows can leave without moving anything under the user.
            sweepExpiredOpen()
        }
        if !wasVisible && isVisible {
            // The periodic history reload skips a hidden window: catch up now.
            if hasRestored, !restoring,
               Date().timeIntervalSince(lastHistoryReload) >= Self.historyReconcileInterval {
                reloadHistory()
            }
        }
        let peekedPaneID = peek.target?.paneID
        for pane in panes {
            let visible = isVisible && (pane.id == selected || pane.id == peekedPaneID)
            for view in pane.surfaces {
                // Always sent: a new surface's flag starts false while its
                // renderer starts visible, so comparing would skip hiding it.
                guard let surface = view.surface else { continue }
                ghostty_surface_set_occlusion(surface, visible)
                view.isWindowVisible = visible
            }
        }
    }

    // MARK: Hidden panes' sizes

    /// The session area's size, measured by the view; hidden panes are sized to it.
    var detailSize: CGSize = .zero {
        didSet { if detailSize != oldValue { schedulePresize() } }
    }

    private var presizeWork: DispatchWorkItem?

    /// Presize once things settle: not on every frame of a live window resize
    /// (each one reflows every hidden terminal and signals every hidden pcode),
    /// and after a newly shown pane has been laid out, so it can be measured.
    func schedulePresize() {
        presizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.presizeHidden() }
        presizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// Give every hidden pane's terminals the size they will have when shown.
    ///
    /// A hidden pane is in no window, so nothing lays its terminals out: they
    /// keep the size they were made with (a few dozen columns), pcode in them
    /// draws to that, and showing one reflows everything at once. Sized to
    /// match the shown pane, showing it changes nothing.
    func presizeHidden() {
        guard let window, detailSize.width > 0, detailSize.height > 0 else { return }
        let scale = window.backingScaleFactor
        let shown = selectedPane
        let shownCard = shown?.surface?.existingPCodeDrawer?.isOpen == true
            ? nil
            : Self.pixels(shown?.surface)
        for pane in panes where pane.id != selected && pane.id != alongsideID {
            guard let surface = pane.surface else { continue }  // Native: no terminal to size.
            let cell = surface.cellSize.height > 0 ? surface.cellSize.height : 18
            let heightPx = UInt32(max(1, PCodeDock.cardHeight(rows: PCodeDock.gridRows, cell: cell) * scale))
            let card: (UInt32, UInt32)
            if let drawer = surface.existingPCodeDrawer, drawer.isOpen {
                let h = PCodeDock.horizontalLayout(
                    in: detailSize.width,
                    drawerOpen: true,
                    drawerFraction: drawer.fraction)
                card = (UInt32(max(1, h.cardWidth * scale)), heightPx)
            } else {
                let h = PCodeDock.horizontalLayout(in: detailSize.width)
                card = shownCard ?? (UInt32(max(1, h.cardWidth * scale)), heightPx)
            }
            Self.setSize(surface, card, scale: scale)
        }
    }

    private static func pixels(_ view: Ghostty.SurfaceView?) -> (UInt32, UInt32)? {
        guard let view, view.window != nil, let surface = view.surface else { return nil }
        let size = ghostty_surface_size(surface)
        guard size.width_px > 0, size.height_px > 0 else { return nil }
        return (size.width_px, size.height_px)
    }

    private static func setSize(_ view: Ghostty.SurfaceView, _ pixels: (UInt32, UInt32), scale: CGFloat) {
        guard let surface = view.surface, view.window == nil else { return }
        let current = ghostty_surface_size(surface)
        guard current.width_px != pixels.0 || current.height_px != pixels.1 else { return }
        ghostty_surface_set_content_scale(surface, scale, scale)
        ghostty_surface_set_size(surface, pixels.0, pixels.1)
    }

    private func adopt(_ pane: PCodeSessionPane) {
        MainActor.assumeIsolated {
            pane.filesStore.willNavigate = { [weak self, weak pane] destination in
                guard let self, let pane, !self.showingBoard else { return }
                if self.alongsidePane === pane {
                    // Only the main pane mounts an inspector. Selection records the split for Back.
                    self.select(pane)
                    return
                }
                guard self.selectedPane === pane else { return }
                if self.showingConductor || !destination.isVisible(in: pane) {
                    self.leaveNavigationLocation()
                }
            }
        }
        if let id = pane.sessionID {
            if unseenIDs.contains(id) { pane.unseen = true }
            if lastSeenTurns[id] == nil {
                lastSeenTurns[id] = historyByID[id]?.turns ?? 0
            }
        }
        let initialKey = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
        activityTracker.record(key: initialKey, activity: activity(for: .pane(pane)))
        pane.onTurnStarted = { [weak self, weak pane] in
            guard let self, let pane else { return }
            self.clearAcknowledgedFailure(for: pane)
        }
        pane.onTurnFinished = { [weak self, weak pane] in
            guard let self, let pane else { return }
            if PCodeUnread.finishedResponseStaysRead(viewed: self.isViewed(pane), alreadyUnread: pane.unseen) {
                self.markSeen(pane)
            } else {
                self.markUnseen(pane)
                // Watching it with something older unread: reading starts counting now.
                if pane.id == self.selected {
                    self.restartDwell()
                }
            }
            self.scheduleHistoryReload()
        }
        var previousActivity = pane.activity
        pane.onActivityChange = { [weak self, weak pane] in
            guard let self else { return }
            if let pane {
                let old = previousActivity
                previousActivity = pane.activity
                if old != pane.activity, let id = pane.sessionID {
                    if old == .waiting { self.resolveAlerts(sessionID: id, kinds: ["approval"]) }
                    if pane.activity == .waiting, old == .running {
                        self.announceTransition(sessionID: id, title: pane.title, kind: "approval")
                    } else if old == .running || old == .waiting {
                        if pane.activity == .failed {
                            self.announceTransition(sessionID: id, title: pane.title, kind: "failed")
                        } else if pane.activity == .idle, old == .running, pane.hostStatus?.outcome != "cancelled" {
                            self.announceTransition(sessionID: id, title: pane.title, kind: "completed")
                        }
                    }
                }
                let key = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
                let resolved = self.activity(for: .pane(pane))
                self.activityTracker.record(key: key, activity: resolved)
                if resolved == .running, old != .running, let id = pane.sessionID {
                    self.reopenBoardTasks(sessionID: id)
                }
                if resolved == .running, self.statusGroupSticky?.key == key {
                    self.statusGroupSticky = nil
                } else if pane.id == self.selected, resolved == .waiting || resolved == .failed {
                    self.pinSelectedIfInNeedsYou()
                }
            }
            // Folder headers always surface live running/waiting/failed dots (collapsed or expanded).
            self.syncKeepAwake()
            self.objectWillChange.send()
        }
        // Sending a prompt in a session is as deliberate as reading gets, and resolves prior errors.
        pane.composer?.onUserSubmit = { [weak self, weak pane] in
            guard let self, let pane else { return }
            let key = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
            if self.statusGroupSticky?.key == key {
                self.statusGroupSticky = nil
            }
            self.markSeen(pane)
            self.clearAcknowledgedFailure(for: pane)
            pane.dismissFailure()
        }
        pane.onBlankEnded = { [weak self] in
            // The draft row becomes a session row, sorted with the others.
            self?.objectWillChange.send()
        }
    }

    // MARK: Unread responses

    /// Whether the user is looking at `pane`: it is the one shown, in the key
    /// window (no window is key while the app is in the background), and that
    /// window is on screen (a locked screen or asleep display leaves it key).
    private func isViewed(_ pane: PCodeSessionPane) -> Bool {
        pane.id == selected && (window?.isKeyWindow ?? false) && windowVisible()
    }

    /// Whether a host's `unseen` flag still stands (not answered with Mark as Read).
    private func hostReportsUnseen(_ host: PCodeHostStatus) -> Bool {
        PCodeUnread.hostReportsUnseen(host, dismissedHostTokens: hostUnseenDismissed)
    }

    private func markUnseen(_ pane: PCodeSessionPane) {
        if !pane.unseen {
            pane.unseen = true
            objectWillChange.send()  // collapsed folder headers
        }
        if let id = pane.sessionID {
            hostUnseenDismissed[id] = nil
            if !unseenIDs.contains(id) { unseenIDs.insert(id) }
        }
    }

    private func markSeen(_ pane: PCodeSessionPane) {
        if let id = pane.sessionID, notificationWatcher.isViewingSession?(id) == true {
            MainActor.assumeIsolated { notificationWatcher.acknowledge(sessionID: id) }
        }
        if pane.unseen {
            pane.unseen = false
            objectWillChange.send()
        }
        if let id = pane.sessionID {
            let liveHost = allHostStatuses[id] ?? pane.hostStatus
            let stoppedEntry = liveHost == nil ? PCodeHostStatus.stoppedUnseenEntry(forSessionID: id) : nil
            PCodeUnread.applyMarkRead(
                sessionID: id,
                diskTurns: PCodeSessionInfo.diskTurnCount(sessionID: id),
                savedTurns: historyByID[id]?.turns,
                liveHost: liveHost,
                stoppedEntry: stoppedEntry,
                unseenIDs: &unseenIDs,
                lastSeenTurns: &lastSeenTurns,
                dismissedHostTokens: &hostUnseenDismissed,
                stoppedAbsorbed: &stoppedUnseenAbsorbed
            )
        }
    }

    /// pcode switched the pane to another session (`/resume`, `/new`, or its
    /// first report): carry an unseen response over to the new ID.
    private func sessionIDChanged(_ pane: PCodeSessionPane, from old: String?) {
        guard old != pane.sessionID else { return }
        if let id = pane.sessionID, lastSeenTurns[id] == nil {
            lastSeenTurns[id] = historyByID[id]?.turns ?? 0
        }
        let oldKey = PCodeUnread.key(sessionID: old, paneID: pane.id)
        let newKey = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
        if old == nil {
            // First session ID binding for a newly created pane (`p:<uuid> -> s:<id>`).
            activityTracker.remap(from: oldKey, to: newKey)
            if let sticky = unreadFilterSticky, sticky == oldKey {
                unreadFilterSticky = newKey
            }
            if statusGroupSticky?.key == oldKey { statusGroupSticky?.key = newKey }
        } else {
            // Switching sessions in-place (`/resume`, `/new`): do not carry over old session pins.
            if unreadFilterSticky == oldKey { unreadFilterSticky = nil }
            if statusGroupSticky?.key == oldKey { statusGroupSticky = nil }
        }
        publishHistory()  // The open set changed without `panes` changing.
        // Recompute sidebar grouping/sorting even when `history` itself didn't change.
        objectWillChange.send()
        // A response that ended before the new ID arrived belongs to it, not the old one.
        let carried = pane.unseen && (old.map { unseenIDs.contains($0) } ?? true)
        if let old, carried { unseenIDs.remove(old) }
        if carried || pane.sessionID.map(unseenIDs.contains) == true {
            markUnseen(pane)
            if pane.id == selected { restartDwell() }
        } else if pane.unseen {
            pane.unseen = false
            objectWillChange.send()
        }
    }

    /// Preserve a request or failure that arrives while the pane is already selected.
    private func pinSelectedIfInNeedsYou() {
        guard showsStatusSections, let pane = selectedPane else { return }
        let key = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
        let row = PCodeSidebarRow.pane(pane)
        guard let pin = PCodeSidebarGrouping.sticky(
            forSelectedKey: key,
            isDraft: pane.isBlank,
            activity: activity(for: row),
            waitingSince: activityTracker.waitingSince[key],
            finishedAt: responseDate(for: row)
        ) else { return }
        if let current = statusGroupSticky, current.key == key {
            // Upgrade urgency without resetting the arrival time on every refresh.
            guard !current.wasWaiting, pin.wasWaiting else { return }
        }
        statusGroupSticky = pin
    }

    /// The window became key or came on screen: the session it shows starts being read.
    func selectedMaybeSeen() {
        // Back at a session that got a response meanwhile: mark where it starts,
        // leaving the scroll position to the transcript's own return-to-pane glide.
        if let pane = selectedPane, pane.unseen, pane.newDividerPosition == nil, isViewed(pane),
           let position = pane.sessionID.flatMap({ lastSeenPositions[$0] })
            .flatMap(PCodeNewDivider.Position.init(encoded:)) {
            pane.newDividerPosition = position
            pane.shownTranscript?.transcriptDocumentView.showNewDivider(after: position, scroll: false)
        }
        pinSelectedIfInNeedsYou()
        restartDwell()
    }

    /// The window stopped being key: nobody is reading, and what the session showed
    /// then is what the user has seen of it.
    func windowStoppedViewing() {
        cancelDwell()
        guard let pane = selectedPane else { return }
        recordLastSeen(pane)
        if !pane.unseen, pane.newDividerPosition != nil {
            pane.newDividerPosition = nil
            pane.shownTranscript?.transcriptDocumentView.showNewDivider(after: nil, scroll: false)
        }
    }

    private func cancelDwell() {
        dwellWork?.cancel()
        dwellWork = nil
        viewedSince = nil
    }

    /// Count the selected session as read once it has been viewed for `PCodeUnread.dwell`.
    /// Restarted whenever what is viewed changes, so stepping past a session with the
    /// next-session shortcuts never reads it.
    private func restartDwell() {
        cancelDwell()
        guard let pane = selectedPane, isViewed(pane) else { return }
        if !pane.unseen {
            guard let id = pane.sessionID, notificationWatcher.isViewingSession?(id) == true,
                  notificationWatcher.history.contains(where: {
                      $0.sessionID == id && !notificationWatcher.readIDs.contains($0.id)
                  }) else { return }
        }
        viewedSince = Date()
        let id = pane.id
        let work = DispatchWorkItem { [weak self] in
            guard let self, let pane = self.selectedPane, pane.id == id, self.isViewed(pane),
                  PCodeUnread.dwellElapsed(viewedSince: self.viewedSince, now: Date()) else { return }
            self.viewedSince = nil
            if pane.unseen {
                self.markSeen(pane)
            } else if let id = pane.sessionID, self.notificationWatcher.isViewingSession?(id) == true {
                MainActor.assumeIsolated { self.notificationWatcher.acknowledge(sessionID: id) }
            }
        }
        dwellWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + PCodeUnread.dwell, execute: work)
    }

    /// The user scrolled `pane`'s transcript to its end: read at once.
    func userReachedTranscriptEnd(_ pane: PCodeSessionPane) {
        if pane.unseen, isViewed(pane) { markSeen(pane) }
    }

    /// Remember how much of `pane`'s transcript the user has seen, as they leave it
    /// read. Left unread (stepped past), what they had seen before still stands.
    private func recordLastSeen(_ pane: PCodeSessionPane) {
        guard !pane.unseen, let id = pane.sessionID,
              let prompts = pane.shownTranscript?.transcriptDocumentView.mainPromptCount, prompts > 0
        else { return }
        lastSeenPositions[id] = PCodeNewDivider.Position(
            prompts: prompts, complete: pane.activity != .running && pane.activity != .waiting).encoded
    }

    /// Context menu or shortcut: mark a session unread or read, whatever kind of row shows it.
    func setUnread(_ unread: Bool, row: PCodeSidebarRow) {
        if let sid = row.sessionID {
            peek.clearHover(sessionID: sid)
        }
        if !unread, let id = row.sessionID {
            MainActor.assumeIsolated { notificationWatcher.acknowledge(sessionID: id) }
        }
        // Explicit Mark as Read also releases a resolved request or failure.
        if !unread, statusGroupSticky?.key == row.key {
            statusGroupSticky = nil
        }
        if case .pane(let pane) = row {
            peek.clearHover(paneID: pane.id)
            if unread { markUnseen(pane) } else { markSeen(pane) }
            if pane.id == selected { cancelDwell() }
            if !unread { pruneExpandedActiveForkParents() }
            return
        }
        guard let id = row.sessionID else { return }
        if unread {
            hostUnseenDismissed[id] = nil
            unseenIDs.insert(id)
        } else {
            let liveHost: PCodeHostStatus?
            if case .hosted(let hosted) = row {
                liveHost = allHostStatuses[id] ?? hosted.host
            } else {
                liveHost = allHostStatuses[id]
            }
            let stoppedEntry = liveHost == nil ? PCodeHostStatus.stoppedUnseenEntry(forSessionID: id) : nil
            PCodeUnread.applyMarkRead(
                sessionID: id,
                diskTurns: PCodeSessionInfo.diskTurnCount(sessionID: id),
                savedTurns: historyByID[id]?.turns,
                liveHost: liveHost,
                stoppedEntry: stoppedEntry,
                rowTurns: row.sessionTurns ?? 0,
                unseenIDs: &unseenIDs,
                lastSeenTurns: &lastSeenTurns,
                dismissedHostTokens: &hostUnseenDismissed,
                stoppedAbsorbed: &stoppedUnseenAbsorbed
            )
            pruneExpandedActiveForkParents()
        }
    }

    /// Whether ⌥⌘U / Window > Mark as Unread can act on the selected session right now.
    var canToggleSelectedUnread: Bool {
        !showingDirectoryPicker
            && !showingBoard
            && !showingGlobalBrowser
            && window?.attachedSheet == nil
            && selectedPane.map { !$0.isBlank } == true
    }

    /// ⌥⌘U / Window > Mark as Unread (or Mark as Read): toggle the selected session's unread state.
    func toggleSelectedUnread() {
        guard canToggleSelectedUnread, let pane = selectedPane else { return }
        setUnread(!pane.unseen, row: .pane(pane))
    }

    // MARK: Row status and error acknowledgment

    /// Disk-derived + live-overlaid status for any sidebar row.
    func statusResolution(for row: PCodeSidebarRow) -> PCodeSidebarStatus.Resolution {
        switch row {
        case .pane(let pane):
            let saved = info(for: pane)
            let host = pane.hostStatus ?? pane.sessionID.flatMap { allHostStatuses[$0] }
            let browserWaiting = Thread.isMainThread
                ? MainActor.assumeIsolated { pane.browserStore.hasAnyTabPaused }
                : false
            let liveActivity: PCodeSessionPane.Activity = browserWaiting ? .waiting : pane.activity
            let ack = pane.sessionID.flatMap { acknowledgedFailures[$0] }
            let isLocked = pane.sessionID.map(lockedRunningIDs.contains) ?? false
            return PCodeSidebarStatus.resolve(
                paneActivity: liveActivity,
                paneFailureReason: pane.liveFailureReason,
                host: host,
                info: saved,
                isLockHeld: isLocked,
                acknowledgedToken: ack,
                paneErrorDismissed: pane.paneErrorDismissed,
                attention: pane.sessionID.flatMap { sessionAttention[$0] })
        case .dormant(let info):
            let latest = historyByID[info.id] ?? info
            return PCodeSidebarStatus.resolve(
                host: allHostStatuses[info.id],
                info: latest,
                isLockHeld: lockedRunningIDs.contains(info.id),
                acknowledgedToken: acknowledgedFailures[info.id],
                attention: sessionAttention[info.id])
        case .hosted(let hosted):
            let latest = historyByID[hosted.id] ?? hosted.info
            return PCodeSidebarStatus.resolve(
                host: hosted.host,
                info: latest,
                isLockHeld: lockedRunningIDs.contains(hosted.id),
                acknowledgedToken: acknowledgedFailures[hosted.id],
                attention: sessionAttention[hosted.id])
        case .recent(let info):
            let latest = historyByID[info.id] ?? info
            return PCodeSidebarStatus.resolve(
                host: allHostStatuses[info.id],
                info: latest,
                isLockHeld: lockedRunningIDs.contains(info.id),
                acknowledgedToken: acknowledgedFailures[info.id],
                attention: sessionAttention[info.id])
        }
    }

    func activity(for row: PCodeSidebarRow) -> PCodeSessionPane.Activity {
        statusResolution(for: row).activity
    }

    /// Clear or restore a session's error state (context menu or inline Dismiss button).
    func setErrorAcknowledged(_ acknowledged: Bool, row: PCodeSidebarRow) {
        if let sid = row.sessionID {
            peek.clearHover(sessionID: sid)
            if acknowledged { resolveAlerts(sessionID: sid, kinds: ["failed"]) }
        }
        if case .pane(let pane) = row {
            peek.clearHover(paneID: pane.id)
            pane.paneErrorDismissed = acknowledged
            if acknowledged {
                pane.dismissFailure()
                pane.composer?.dismissAuthRetry()
            } else {
                pane.restoreFailure()
            }
            if let id = pane.sessionID {
                if acknowledged {
                    let host = pane.hostStatus ?? allHostStatuses[id]
                    if let token = PCodeSidebarStatus.currentFailureToken(host: host, info: historyByID[id]) {
                        acknowledgedFailures[id] = token
                    }
                } else {
                    acknowledgedFailures.removeValue(forKey: id)
                }
            }
            if acknowledged { pruneExpandedActiveForkParents() }
            objectWillChange.send()
            return
        }
        guard let id = row.sessionID else { return }
        if acknowledged {
            let host = allHostStatuses[id]
            if let token = PCodeSidebarStatus.currentFailureToken(host: host, info: historyByID[id]) {
                acknowledgedFailures[id] = token
            }
            pruneExpandedActiveForkParents()
        } else {
            acknowledgedFailures.removeValue(forKey: id)
        }
        objectWillChange.send()
    }

    /// Forget any persisted error acknowledgment for `pane`'s session when a new turn starts or the user submits.
    private func clearAcknowledgedFailure(for pane: PCodeSessionPane) {
        pane.paneErrorDismissed = false
        if let id = pane.sessionID, acknowledgedFailures[id] != nil {
            acknowledgedFailures.removeValue(forKey: id)
        }
    }

    func isUnread(_ row: PCodeSidebarRow) -> Bool {
        PCodeProjectGroup.isUnread(row, unseenIDs: unseenIDs)
    }

    /// Every session row, in sidebar order (as the current Group By lays them out).
    var sidebarRows: [PCodeSidebarRow] {
        switch sidebarGroupMode {
        case .status:
            return flatSidebarSections().flatMap { $0.entries.map(\.row) }
        case .none:
            return ungroupedSidebarRows.map(\.row)
        case .project:
            return projectGroups.flatMap { laidOutRows(for: $0, collapsedParents: []).map(\.row) }
        }
    }

    /// Group By None: every session across all folders, drafts first, then most recent first.
    var ungroupedSidebarRows: [(row: PCodeSidebarRow, folder: String)] {
        var seenKeys: Set<String> = []
        var entries: [(row: PCodeSidebarRow, folder: String, isDraft: Bool, date: Date)] = []
        for group in projectGroups {
            let drafts = group.draftPaneIDs
            for row in group.visualRows where seenKeys.insert(row.key).inserted {
                var isDraft = false
                if case .pane(let pane) = row { isDraft = drafts.contains(pane.id) }
                entries.append((row, group.name, isDraft, recentActivityDate(for: row) ?? .distantPast))
            }
        }
        // Stable: ties keep folder order.
        let ordered = entries.enumerated().sorted { a, b in
            if a.element.isDraft != b.element.isDraft { return a.element.isDraft }
            if a.element.date != b.element.date { return a.element.date > b.element.date }
            return a.offset < b.offset
        }
        return ordered.map { (row: $0.element.row, folder: $0.element.folder) }
    }

    /// Status sections across all projects, before disclosure and idle history limits.
    func flatSidebarSections() -> [(kind: PCodeSidebarFlatSectionKind, entries: [(row: PCodeSidebarRow, folder: String)])] {
        var entries: [(row: PCodeSidebarRow, folder: String)] = []
        var candidates: [PCodeSidebarGrouping.Candidate<Int>] = []
        var seenKeys: Set<String> = []
        for group in projectGroups {
            let starred = group.starredSessionIDs
            let drafts = group.draftPaneIDs
            for row in group.visualRows {
                guard seenKeys.insert(row.key).inserted else { continue }
                let idx = entries.count
                entries.append((row: row, folder: group.name))
                let isDraft: Bool
                if case .pane(let pane) = row {
                    isDraft = drafts.contains(pane.id)
                } else {
                    isDraft = false
                }
                let isStarred = row.sessionID.map(starred.contains) == true
                let resolvedActivity = group.rowActivities[row.key] ?? activity(for: row)
                candidates.append(PCodeSidebarGrouping.Candidate(
                    id: idx,
                    key: row.key,
                    sessionID: row.sessionID,
                    forkedFrom: forkedFrom(for: row),
                    isDraft: isDraft,
                    isStarred: isStarred,
                    activity: resolvedActivity,
                    isUnread: isUnread(row),
                    waitingSince: activityTracker.waitingSince[row.key],
                    finishedAt: responseDate(for: row),
                    runningSince: activityTracker.runningSince[row.key],
                    recencyDate: recencyDate(for: row),
                    createdDate: createdDate(for: row),
                    unreadOpenedAt: row.sessionID.flatMap { unreadOpenedAt[$0] }
                ))
            }
        }
        return PCodeSidebarGrouping.flatSections(candidates, sticky: statusGroupSticky).map { section in
            (kind: section.kind, entries: section.ids.map { entries[$0] })
        }
    }

    /// Parent session ID for a sidebar row, when it was forked from another session.
    func forkedFrom(for row: PCodeSidebarRow) -> String? {
        switch row {
        case .pane(let pane):
            return pane.forkedFrom ?? info(for: pane)?.forkedFrom ?? pane.hostStatus?.forkedFrom
        case .dormant(let info), .recent(let info):
            return info.forkedFrom
        case .hosted(let hosted):
            return hosted.info.forkedFrom ?? hosted.host.forkedFrom
        }
    }

    /// Display title for any sidebar row (used for fork tooltips and Fork sheet headers).
    func displayTitle(for row: PCodeSidebarRow) -> String {
        switch row {
        case .pane(let pane):
            return displayTitle(for: pane)
        case .dormant(let info):
            let host = hostStatus(forSession: info.id)
            return Self.displayTitle(paneTitle: host?.title ?? "", savedLabel: info.label)
        case .hosted(let hosted):
            return hosted.title
        case .recent(let info):
            return info.label
        }
    }

    /// Toggle whether `sessionID`'s nested forks are collapsed in Idle / Classic mode.
    func toggleForkCollapsed(_ sessionID: String) {
        peek.clearHoverAndUnpinned()
        if collapsedForkParents.contains(sessionID) {
            collapsedForkParents.remove(sessionID)
        } else {
            collapsedForkParents.insert(sessionID)
            expandedActiveForkParents.remove(sessionID)
        }
    }

    /// Toggle whether `sessionID`'s quiet/idle forks are expanded while its family is in an
    /// active status section (`Inbox` / `Running`).
    func toggleActiveForksExpanded(_ sessionID: String) {
        peek.clearHoverAndUnpinned()
        if expandedActiveForkParents.contains(sessionID) {
            expandedActiveForkParents.remove(sessionID)
        } else {
            expandedActiveForkParents.insert(sessionID)
        }
    }

    /// Expand `sessionID` and its fork ancestors inside active status sections (used when
    /// creating an idle background fork under a parent in `Inbox` / `Running`).
    private func revealActiveFork(sessionID: String) {
        var current: String? = sessionID
        var seen: Set<String> = []
        while let sid = current, !sid.isEmpty, seen.insert(sid).inserted {
            expandedActiveForkParents.insert(sid)
            current = panes.first(where: { $0.sessionID == sid })?.forkedFrom
                ?? historyByID[sid]?.forkedFrom
                ?? hostStatus(forSession: sid)?.forkedFrom
        }
    }

    /// Drop stale `expandedActiveForkParents` entries once their family leaves `Inbox`/`Running`,
    /// so quiet forks start neatly folded again the next time the family becomes active.
    private func pruneExpandedActiveForkParents() {
        guard !expandedActiveForkParents.isEmpty else { return }
        guard sidebarSortMode == .byStatus else {
            expandedActiveForkParents.removeAll()
            return
        }
        var activeSectionSessionIDs: Set<String> = []
        for group in projectGroups {
            let rows = group.visualRows
            let sections = statusFamilySections(for: group, rows: rows)
            for section in sections where section.kind == .needsYou || section.kind == .running {
                for idx in section.ids {
                    if let sid = rows[idx].sessionID, !sid.isEmpty {
                        activeSectionSessionIDs.insert(sid)
                    }
                }
            }
        }
        let pruned = expandedActiveForkParents.intersection(activeSectionSessionIDs)
        if pruned != expandedActiveForkParents {
            expandedActiveForkParents = pruned
        }
    }

    /// Compute conveyor-belt `FamilySection`s for `group` and its `rows`.
    private func statusFamilySections(
        for group: PCodeProjectGroup,
        rows: [PCodeSidebarRow]
    ) -> [PCodeSidebarGrouping.FamilySection<Int>] {
        let starred = group.starredSessionIDs
        let drafts = group.draftPaneIDs
        let candidates: [PCodeSidebarGrouping.Candidate<Int>] = rows.enumerated().map { idx, row in
            let isDraft: Bool
            if case .pane(let pane) = row {
                isDraft = drafts.contains(pane.id)
            } else {
                isDraft = false
            }
            let isStarred = row.sessionID.map(starred.contains) == true
            let resolvedActivity = group.rowActivities[row.key] ?? activity(for: row)
            return PCodeSidebarGrouping.Candidate(
                id: idx,
                key: row.key,
                sessionID: row.sessionID,
                forkedFrom: forkedFrom(for: row),
                isDraft: isDraft,
                isStarred: isStarred,
                activity: resolvedActivity,
                isUnread: isUnread(row),
                waitingSince: activityTracker.waitingSince[row.key],
                finishedAt: responseDate(for: row),
                runningSince: activityTracker.runningSince[row.key],
                recencyDate: recencyDate(for: row),
                createdDate: createdDate(for: row)
            )
        }
        return PCodeSidebarGrouping.familySections(candidates, sticky: statusGroupSticky)
    }

    /// Expand any collapsed ancestor fork parents so `sessionID` is visible in the sidebar.
    func revealFork(sessionID: String?) {
        guard !collapsedForkParents.isEmpty, var current = sessionID, !current.isEmpty else { return }
        var seen: Set<String> = []
        while seen.insert(current).inserted {
            let parent = panes.first(where: { $0.sessionID == current })?.forkedFrom
                ?? historyByID[current]?.forkedFrom
                ?? hostStatus(forSession: current)?.forkedFrom
            guard let parent, !parent.isEmpty else { break }
            collapsedForkParents.remove(parent)
            current = parent
        }
    }

    /// Visual display items for `group`: rows and quiet-fork toggles, ordered by status
    /// section when `sidebarSortMode == .byStatus`.
    func folderDisplayItems(
        for group: PCodeProjectGroup,
        collapsedParents: Set<String>? = nil
    ) -> [PCodeSidebarFolderItem] {
        let rows = group.visualRows
        let starred = group.starredSessionIDs
        let drafts = group.draftPaneIDs
        let collapsed = collapsedParents ?? collapsedForkParents
        var externalTitles: [String: String] = [:]
        for row in rows {
            if let sid = row.sessionID, !sid.isEmpty {
                externalTitles[sid] = displayTitle(for: row)
            }
            if let parentID = forkedFrom(for: row), externalTitles[parentID] == nil {
                if let saved = historyByID[parentID] {
                    externalTitles[parentID] = saved.label
                } else if let pane = panes.first(where: { $0.sessionID == parentID }) {
                    externalTitles[parentID] = displayTitle(for: pane)
                }
            }
        }

        func layoutNodesSubset(
            _ indices: [Int],
            section: PCodeSidebarSectionKind?,
            activeIDs: Set<Int> = [],
            foldQuietBranches: Bool = false,
            preserveRootOrder: Bool = false,
            tierForRow: (Int, PCodeSidebarRow) -> Int
        ) -> [PCodeSidebarFolderItem] {
            let items: [PCodeSidebarForkTree.Item<Int>] = indices.map { idx in
                let row = rows[idx]
                return PCodeSidebarForkTree.Item(
                    id: idx,
                    sessionID: row.sessionID,
                    forkedFrom: forkedFrom(for: row),
                    tier: tierForRow(idx, row),
                    title: displayTitle(for: row),
                    isActive: activeIDs.contains(idx)
                )
            }
            let nodes = PCodeSidebarForkTree.layoutNodes(
                items: items,
                collapsedParents: collapsed,
                expandedActiveParents: expandedActiveForkParents,
                foldQuietBranches: foldQuietBranches,
                externalParentTitles: externalTitles,
                preserveRootOrder: preserveRootOrder
            )
            return nodes.map { node in
                switch node {
                case .item(let entry):
                    return .row(
                        PCodeSidebarForkTree.Entry(
                            row: rows[entry.id],
                            depth: entry.depth,
                            isFork: entry.isFork,
                            isFirstSibling: entry.isFirstSibling,
                            isLastSibling: entry.isLastSibling,
                            ancestorHasMoreSiblings: entry.ancestorHasMoreSiblings,
                            directChildCount: entry.directChildCount,
                            totalDescendantCount: entry.totalDescendantCount,
                            isCollapsed: entry.isCollapsed,
                            collapseControl: entry.collapseControl,
                            parentTitle: entry.parentTitle
                        ),
                        section: section
                    )
                case .quietToggle(let toggle):
                    return .quietForksToggle(toggle, section: section ?? .needsYou)
                }
            }
        }

        if sidebarSortMode == .classic {
            return layoutNodesSubset(Array(rows.indices), section: nil) { _, row in
                switch row {
                case .pane(let pane) where drafts.contains(pane.id):
                    return -1
                case .pane(let pane) where pane.sessionID.map(starred.contains) == true:
                    return 0
                case .dormant(let info) where starred.contains(info.id):
                    return 0
                case .hosted(let hosted) where starred.contains(hosted.id):
                    return 0
                case .recent(let info) where starred.contains(info.id):
                    return 0
                case .pane, .dormant, .hosted:
                    return 1
                case .recent:
                    return 2
                }
            }
        }

        let sections = statusFamilySections(for: group, rows: rows)
        let selectedKey = selectedRowKey
        let allowQuietFold = collapsedParents == nil
        var result: [PCodeSidebarFolderItem] = []
        result.reserveCapacity(rows.count)

        for section in sections {
            let isActiveSection = section.kind == .needsYou || section.kind == .running
            var visibleActiveIDs = section.activeIDs
            if let selectedKey {
                for idx in section.ids where rows[idx].key == selectedKey {
                    visibleActiveIDs.insert(idx)
                }
            }
            let sectionItems = layoutNodesSubset(
                section.ids,
                section: section.kind,
                activeIDs: visibleActiveIDs,
                foldQuietBranches: allowQuietFold && isActiveSection,
                preserveRootOrder: true
            ) { idx, _ in
                section.memberTiers[idx] ?? 4
            }
            result.append(contentsOf: sectionItems)
        }
        return result
    }

    /// Visual tree layout of `group`'s rows in the active sidebar sort mode, with forks
    /// nested directly beneath their parent.
    func laidOutRows(
        for group: PCodeProjectGroup,
        collapsedParents: Set<String>? = nil
    ) -> [PCodeSidebarForkTree.Entry] {
        folderDisplayItems(for: group, collapsedParents: collapsedParents).compactMap(\.rowEntry)
    }

    /// Pure unread counter matching `sidebarRows.filter(isUnread).count` without
    /// rebuilding/sorting `projectGroups` or laying out fork trees.
    static func countUnread(
        panes: [PCodeSessionPane],
        projectPathForPane: (PCodeSessionPane) -> String,
        dormant: [PCodeSessionInfo],
        projectPathForDormant: (PCodeSessionInfo) -> String = { $0.normalizedProjectPath },
        history: [PCodeSessionInfo],
        detachedHostStatuses: [String: PCodeHostStatus],
        hiddenFolders: Set<String>,
        starredSessionIDs: Set<String>,
        unseenIDs: Set<String>
    ) -> Int {
        var count = 0
        for pane in panes where pane.unseen { count += 1 }
        guard !unseenIDs.isEmpty else { return count }

        var openIDs = Set<String>()
        openIDs.reserveCapacity(panes.count + dormant.count)
        for pane in panes {
            if let id = pane.sessionID { openIDs.insert(id) }
        }
        for info in dormant {
            openIDs.insert(info.id)
            if unseenIDs.contains(info.id) { count += 1 }
        }

        // Only compute active project folders when an unseen recent falls in a hidden folder.
        var activeProjects: Set<String>? = nil
        func isActiveProject(_ project: String) -> Bool {
            if let cached = activeProjects { return cached.contains(project) }
            var built = Set<String>()
            for pane in panes { built.insert(projectPathForPane(pane)) }
            for info in dormant { built.insert(projectPathForDormant(info)) }
            for info in history where !openIDs.contains(info.id) && detachedHostStatuses[info.id] != nil {
                built.insert(info.normalizedProjectPath)
            }
            activeProjects = built
            return built.contains(project)
        }

        for info in history where unseenIDs.contains(info.id) && !openIDs.contains(info.id) {
            if detachedHostStatuses[info.id] != nil {
                count += 1
            } else {
                let project = info.normalizedProjectPath
                if starredSessionIDs.contains(info.id)
                    || !hiddenFolders.contains(project)
                    || isActiveProject(project)
                {
                    count += 1
                }
            }
        }
        return count
    }

    /// How many sessions have an unread response.
    var unreadCount: Int {
        Self.countUnread(
            panes: panes,
            projectPathForPane: { projectPath(for: $0) },
            dormant: dormant,
            projectPathForDormant: { (historyByID[$0.id] ?? $0).normalizedProjectPath },
            history: history,
            detachedHostStatuses: detachedHostStatuses,
            hiddenFolders: hiddenFolders,
            starredSessionIDs: starredSessionIDs,
            unseenIDs: unseenIDs
        )
    }

    /// When `row`'s latest response finished, as its subtitle shows it.
    func responseDate(for row: PCodeSidebarRow) -> Date? {
        switch row {
        case .pane(let pane): return pane.lastResponseDate(saved: info(for: pane))
        case .dormant(let info), .recent(let info): return info.updatedDate
        case .hosted(let hosted): return hosted.updatedDate
        }
    }

    /// When `row`'s session was created (fixed order in Pinned).
    func createdDate(for row: PCodeSidebarRow) -> Date? {
        switch row {
        case .pane(let pane): return pane.sortDate(saved: info(for: pane))
        case .dormant(let info), .recent(let info): return info.createdDate
        case .hosted(let hosted): return hosted.info.createdDate
        }
    }

    /// Recent follows turn boundaries, not when the workspace first noticed a running host.
    /// `host.py` touches `updated` on turn start/finish, not streaming, attach or approval
    /// updates. Keep the start fixed through mid-turn manifest writes (e.g. compaction).
    static func recentActivityDate(
        host: PCodeHostStatus?, updated: Date?, completed: Date?, created: Date?
    ) -> Date? {
        var finished: Date?
        if let host, host.updated > 0 {
            let boundary = Date(timeIntervalSince1970: host.updated)
            if host.isWorking { return boundary }
            if host.state == "idle" { finished = boundary }
        }
        return [updated, completed, finished].compactMap { $0 }.max() ?? created
    }

    private func recentActivityDate(for row: PCodeSidebarRow) -> Date? {
        switch row {
        case .pane(let pane):
            guard let id = pane.sessionID else { return pane.sortDate(saved: nil) }
            let saved = historyByID[id]
            let host = pane.hostStatus?.sessionID == id ? pane.hostStatus : allHostStatuses[id]
            return Self.recentActivityDate(
                host: host, updated: saved?.updatedDate,
                completed: pane.lastResponseDate, created: pane.sortDate(saved: saved))
        case .dormant(let info), .recent(let info):
            let saved = historyByID[info.id] ?? info
            return Self.recentActivityDate(
                host: allHostStatuses[info.id], updated: saved.updatedDate, completed: nil, created: saved.createdDate)
        case .hosted(let hosted):
            return Self.recentActivityDate(
                host: hosted.host, updated: hosted.info.updatedDate, completed: nil, created: hosted.info.createdDate)
        }
    }

    /// Most recent activity or creation date for `row` (newest-first order in Inactive).
    func recencyDate(for row: PCodeSidebarRow) -> Date? {
        switch row {
        case .pane(let pane):
            let saved = info(for: pane)
            return pane.lastResponseDate(saved: saved) ?? pane.sortDate(saved: saved)
        case .dormant(let info), .recent(let info):
            return info.updatedDate ?? info.createdDate
        case .hosted(let hosted):
            return hosted.updatedDate ?? hosted.info.createdDate
        }
    }

    /// The unread filter's flat list: unread rows from every folder, oldest finished
    /// response first, with the folder each belongs to.
    var unreadFilterRows: [(row: PCodeSidebarRow, folder: String)] {
        var byKey: [String: (row: PCodeSidebarRow, folder: String)] = [:]
        var candidates: [PCodeUnreadCandidate] = []
        for group in projectGroups {
            for row in group.visualRows {
                byKey[row.key] = (row, group.name)
                candidates.append(PCodeUnreadCandidate(
                    key: row.key, finishedAt: responseDate(for: row), unread: isUnread(row)))
            }
        }
        return PCodeUnread.filterOrder(candidates, sticky: unreadFilterSticky).compactMap { byKey[$0] }
    }

    /// The selected session's row key.
    fileprivate var selectedRowKey: String? {
        selectedPane.map { PCodeUnread.key(sessionID: $0.sessionID, paneID: $0.id) }
    }

    /// Show `row`'s session, starting it if it has no pane, as a click on it does.
    func activate(_ row: PCodeSidebarRow) {
        switch row {
        case .pane(let pane): select(pane)
        case .dormant(let info): wake(info.id)
        case .hosted(let hosted): open(hosted.info)
        case .recent(let info): open(info)
        }
    }

    /// A click on `row` in the sidebar: its highlight moves at once, and the session is
    /// shown (`activate`) once that is on screen, so a slow switch still answers the click.
    func choose(_ row: PCodeSidebarRow) {
        navigationGeneration &+= 1
        pendingSplit = nil
        if case .pane(let pane) = row, pane.id == selected { return select(pane) }
        let key = row.key
        pendingSelection.choose(key) { [weak self] in
            guard let self else { return }
            // Closed in the moment since the click.
            if case .pane(let pane) = row, !self.panes.contains(where: { $0 === pane }) {
                return self.pendingSelection.settle(key)
            }
            // Opened since the click (a dormant row woken by Peek): show that pane.
            if let id = row.sessionID, let pane = self.panes.first(where: { $0.sessionID == id }) {
                return self.select(pane)
            }
            self.activate(row)
            // Selecting settles it. Still pending, the session didn't open, unless it is
            // a dormant one waiting for its old host to go (`wake` settles that).
            if row.sessionID.map(self.waking.contains) != true { self.pendingSelection.settle(key) }
        }
    }

    /// Next/Previous Unread: the next unread session after the selected one, in sidebar
    /// order (the filter's order while it is on), wrapping around.
    func selectUnread(forward: Bool) {
        let rows = unreadFilterOn ? unreadFilterRows.map(\.row) : sidebarRows
        let unread = Set(rows.filter(isUnread).map(\.key))
        guard let key = PCodeUnread.neighbour(
            in: rows.map(\.key), unread: unread, current: selectedRowKey, forward: forward),
            let row = rows.first(where: { $0.key == key })
        else {
            nothingUnreadSignal += 1
            return
        }
        if showingDirectoryPicker { showingDirectoryPicker = false }
        activate(row)
    }

    // MARK: Session search

    /// Turn the sidebar into session search (`/resume`, ⌘⇧O, the sidebar's magnifier),
    /// scoped to the selected session's project. Again while open, it just refocuses the field.
    /// A folder header's magnifier passes `projectPath` to search that folder instead.
    @MainActor
    func beginSessionSearch(projectPath: String? = nil) {
        if sidebarAutoHide {
            cancelSidebarHide()
            sidebarRevealed = true
        }
        guard !sessionSearchActive else { return sessionSearch.focus() }
        sessionSearch.begin(projectPath: (projectPath ?? selectedPane?.projectPath).map(Self.normalizePath))
        sessionSearchActive = true
    }

    @MainActor
    func endSessionSearch() {
        guard sessionSearchActive else { return }
        sessionSearchActive = false
        sessionSearch.end()
        scheduleSidebarHideIfPointerOutside()
        selectedPane?.focusInput()
    }

    /// Open a search result, scrolled to `turnID` when given, and close the search.
    @MainActor
    func openSearchResult(sessionID: String, turnID: String?) {
        let reveal: @MainActor (PCodeSessionInfo) -> Void = { [weak self] info in
            guard let self else { return }
            self.endSessionSearch()
            if let turnID, let current = self.selectedPane, current.sessionID == info.id, !self.showingBoard,
               current.navigationPosition?() != .turn(turnID, offset: -12) {
                self.leaveNavigationLocation()
            }
            self.open(info)
            guard let turnID, let pane = self.panes.first(where: { $0.sessionID == info.id }) else { return }
            // After the selection settles, so a pane already loaded scrolls now.
            let generation = self.navigationGeneration
            DispatchQueue.main.async { [weak self, weak pane] in
                guard let self, self.navigationGeneration == generation, self.selectedPane === pane else { return }
                pane?.revealTurn(turnID)
            }
        }
        if let info = historyByID[sessionID] { return reveal(info) }
        // Saved since the last sidebar reload.
        reloadHistory { [weak self] _ in
            guard let info = self?.historyByID[sessionID] else { return }
            MainActor.assumeIsolated { reveal(info) }
        }
    }

    fileprivate func updateDockBadge() {
        let label = PCodeNotificationSettings().badge ? PCodeUnread.badgeLabel(unreadCount) : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
    }

    func select(_ pane: PCodeSessionPane, preservePeekPromotion: Bool = false, recordHistory: Bool = true) {
        if recordHistory && (showingBoard || selected != pane.id) { leaveNavigationLocation() }
        if !preservePeekPromotion {
            peekPromotion = peek.promoteToActive(
                paneID: pane.id,
                sessionID: pane.sessionID,
                isTerminalPane: pane.surface != nil
            )
        }
        showingGlobalBrowser = false
        showingBoard = false
        let previous = selectedPane
        let changing = selected != pane.id
        if changing, let leaving = previous {
            // The composer being left keeps its unsent text as a draft (`drafts.py`).
            leaving.composer?.saveDrafts()
            recordLastSeen(leaving)
            leaving.newDividerPosition = nil
        }
        if changing {
            if pane.unseen, let id = pane.sessionID { unreadOpenedAt[id] = Date() }
            // Unread as it is opened: the transcript marks where the new part starts.
            pane.newDividerPosition = pane.unseen
                ? pane.sessionID.flatMap { lastSeenPositions[$0] }.flatMap(PCodeNewDivider.Position.init(encoded:))
                : nil
            let selectedKey = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
            if unreadFilterOn {
                unreadFilterSticky = PCodeUnread.sticky(
                    afterSelecting: selectedKey, shown: unreadFilterRows.map(\.row.key))
            }
            if showsStatusSections {
                let row = PCodeSidebarRow.pane(pane)
                statusGroupSticky = PCodeSidebarGrouping.sticky(
                    forSelectedKey: selectedKey,
                    isDraft: pane.isBlank,
                    activity: activity(for: row),
                    waitingSince: activityTracker.waitingSince[selectedKey],
                    finishedAt: responseDate(for: row)
                )
            } else {
                statusGroupSticky = nil
            }
            pruneExpandedActiveForkParents()
        }
        // Hibernation counts from when a pane was last on screen, the one left included.
        let now = Date()
        previous?.lastShownAt = now
        pane.lastShownAt = now
        noteShown(previous)
        noteShown(pane)
        if let sessionID = pane.sessionID {
            revealFork(sessionID: sessionID)
        } else if let parent = pane.forkedFrom {
            collapsedForkParents.remove(parent)
            revealFork(sessionID: parent)
        }
        selected = pane.id
        pendingSelection.settle()
        conductorPreviousResponder = nil
        // Docked Conductor takes the right edge `/btw` uses, so don't leave a hidden drawer open
        // on the newly selected pane (its Side pill would look active and swallow the first click).
        if showingConductor && !isConductorPoppedOut,
           let composer = pane.composer, composer.btwDrawer.isOpen {
            composer.closeBtw()
        }
        saveSelected()
        // A new session left untouched goes away rather than lingering in the sidebar.
        // Selection has already moved, so `close` leaves it alone; and a pane `close`
        // removed first is no longer `selectedPane` when it selects the next one.
        if let previous, previous !== pane,
           PCodeBlankPane.shouldDiscardOnDeselect(
               isBlank: previous.isBlank,
               hasDraft: previous.hasDraft,
               hasShell: previous.shell != nil,
               restarting: restarting) {
            close(previous)
        }
        if changing { restartDwell() }
        syncOcclusion()
        // The pane just hidden keeps its size; the others follow the shown one.
        schedulePresize()
        // After SwiftUI has put the pane's views in the window.
        let skipFocus = suppressNextSelectFocus
        DispatchQueue.main.async { [weak self, weak pane] in
            guard let self, let pane, self.selectedPane === pane, !skipFocus, !self.isConductorSplitOverlay else {
                return
            }
            pane.focusInput()
        }
    }

    /// Maximum automatic host relaunches before showing the fallback error card with Reopen.
    static let maxHostRelaunchAttempts = 2
    /// How long a pane with a live host entry is allowed to boot before being treated as stuck.
    private static let bootingHostGrace: TimeInterval = 30

    /// Reset automatic relaunch state once a pane's transcript connects to its host.
    func noteHostConnected(for surface: Ghostty.SurfaceView) {
        surface.pcodeHostRelaunchAttempt = 0
        if let pane = panes.first(where: { $0.surface === surface }) {
            pane.hostRelaunchAttempts = 0
            pane.sawOpenElsewhere = false
        }
    }

    /// Decide whether a pane whose host never appeared (or stopped) should relaunch in place,
    /// keep waiting, or show the fallback failure card. Pure decision helper for unit tests.
    static func hostRecoveryAction(
        attempts: Int,
        maxAttempts: Int = maxHostRelaunchAttempts,
        isManual: Bool,
        needsInput: Bool,
        hostEntryAlive: Bool,
        unavailableDuration: TimeInterval,
        openElsewhere: Bool,
        sawOpenElsewhere: Bool = false
    ) -> PCodeLiveTranscriptController.RelaunchOutcome? {
        if !isManual {
            if needsInput { return .keepWaiting }
            if hostEntryAlive && unavailableDuration < bootingHostGrace { return .keepWaiting }
        }
        if openElsewhere {
            if !isManual && !sawOpenElsewhere {
                return .keepWaiting
            }
            return .failed("This session is open in another terminal.")
        }
        let effectiveAttempts = isManual ? 0 : attempts
        if effectiveAttempts >= maxAttempts {
            return nil // Caller attaches log tail and returns `.failed(...)`.
        }
        return .relaunched(attempt: effectiveAttempts + 1, maxAttempts: maxAttempts)
    }

    /// Relaunch a session pane's host in place when its host failed to start or died unexpectedly.
    func handleHostUnavailable(
        for surface: Ghostty.SurfaceView,
        isManual: Bool,
        unavailableDuration: TimeInterval = 0
    ) -> PCodeLiveTranscriptController.RelaunchOutcome {
        guard !restarting,
              let index = panes.firstIndex(where: { $0.surface === surface })
        else {
            return .keepWaiting
        }
        let pane = panes[index]
        let sessionID = pane.sessionID.flatMap { $0.isEmpty ? nil : $0 }
        let entries = PCodeSessionInfo.liveHostEntries()
        let hostEntryAlive = entries.contains { entry in
            if let sid = sessionID, entry.sessionID == sid { return true }
            if let hid = pane.hostID ?? pane.launchHostID, !hid.isEmpty, entry.id == hid { return true }
            return false
        }
        let openElsewhere: Bool = {
            guard let sid = sessionID else { return false }
            let isHosted = entries.contains { $0.sessionID == sid }
            return !isHosted && PCodeSessionInfo.isOpen(sid)
        }()
        let decision = Self.hostRecoveryAction(
            attempts: pane.hostRelaunchAttempts,
            maxAttempts: Self.maxHostRelaunchAttempts,
            isManual: isManual,
            needsInput: surface.existingPCodeDock?.needsInput == true,
            hostEntryAlive: hostEntryAlive,
            unavailableDuration: unavailableDuration,
            openElsewhere: openElsewhere,
            sawOpenElsewhere: pane.sawOpenElsewhere)
        pane.sawOpenElsewhere = openElsewhere
        guard let decision else {
            let tail = PCodeSessionInfo.hostLogTail(hostID: pane.launchHostID)
                ?? PCodeSessionInfo.hostLogTail(hostID: pane.hostID ?? pane.lastHostID)
            return .failed(tail ?? "The session host didn't start in time.")
        }
        guard case .relaunched(let attempt, let maxAttempts) = decision else {
            return decision
        }
        // Stop any stuck or broken host for this pane before spawning its replacement,
        // so the new pane doesn't reattach to the same host or leak an orphan.
        let oldHostID = pane.hostID ?? pane.lastHostID ?? pane.hostStatus?.hostID ?? pane.launchHostID
        if Self.stopHost(hostID: oldHostID, sessionID: sessionID).isEmpty,
           let launchHostID = pane.launchHostID {
            for delay in [2.0, 6.0] {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                    _ = Self.stopHost(hostID: launchHostID, sessionID: nil)
                }
            }
        }
        let args = sessionID.map { ["--host", "-c", $0] } ?? ["--host"]
        guard let fresh = makePane(
            args: args,
            directory: pane.directory,
            projectPath: pane.projectPath,
            sessionID: sessionID
        ) else {
            return .failed("Could not start a new session pane.")
        }
        fresh.openedLabel = pane.openedLabel
        fresh.unseen = pane.unseen
        fresh.hostRelaunchAttempts = attempt
        fresh.surface?.pcodeHostRelaunchAttempt = attempt
        MainActor.assumeIsolated {
            fresh.inspectorState.isOpen = pane.inspectorState.isOpen
            fresh.inspectorState.activeTab = pane.inspectorState.activeTab
            fresh.inspectorState.adoptFileList(from: pane.inspectorState)
            fresh.inspectorState.viewerMode = pane.inspectorState.viewerMode
            fresh.inspectorState.activityFilter = pane.inspectorState.activityFilter
            fresh.inspectorState.activityToolFilter = pane.inspectorState.activityToolFilter
            fresh.inspectorState.diffScope = pane.inspectorState.diffScope
            fresh.inspectorState.uncommittedOnly = pane.inspectorState.uncommittedOnly
            fresh.inspectorState.diffLayout = pane.inspectorState.diffLayout
            fresh.inspectorState.splitFraction = pane.inspectorState.splitFraction
            fresh.inspectorState.isExpanded = pane.inspectorState.isExpanded
            fresh.inspectorState.focusedFilePath = pane.inspectorState.focusedFilePath
            fresh.inspectorState.focusedAgentID = pane.inspectorState.focusedAgentID
            fresh.inspectorState.focusedCommandID = pane.inspectorState.focusedCommandID
            fresh.inspectorState.collapsedFiles = pane.inspectorState.collapsedFiles
            fresh.inspectorState.followAgent = pane.inspectorState.followAgent
        }
        if let shell = pane.shell {
            fresh.setShell(shell)
            fresh.shellVisible = pane.shellVisible
            pane.setShell(nil)
        }
        adopt(fresh)
        peek.clearHover(paneID: pane.id)
        let wasSelected = (selected == pane.id)
        panes[index] = fresh
        if let surface = pane.surface { PCode.retire(surface) }
        pane.detachAgentHandlers()
        pane.composer?.stop()
        schedulePresize()
        if wasSelected {
            select(fresh, recordHistory: false)
        } else {
            syncOcclusion()
        }
        return .relaunched(attempt: attempt, maxAttempts: maxAttempts)
    }

    /// Ask to close `pane`: pcode's terminal reports back through the close
    /// notification, which confirms first if pcode is still running.
    func requestClose(_ pane: PCodeSessionPane) {
        // A native pane has no terminal to ask: closing it just stops its host.
        guard let surface = pane.surface?.surface else { return close(pane) }
        ghostty.requestClose(surface: surface)
    }

    /// Stop any running background host for `hostID` or `sessionID` (`SIGTERM`),
    /// so closing a workspace pane ends its session rather than detaching.
    @discardableResult
    static func stopHost(
        hostID: String?,
        sessionID: String?,
        in directory: URL = PCodeSessionInfo.hostRoot,
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && PCodeProcess.isPCodeOrHost($0) },
        signal: (Int32) -> Void = { _ = kill($0, SIGTERM) }
    ) -> [Int32] {
        let validHost = (hostID?.isEmpty == false) ? hostID : nil
        let validSession = (sessionID?.isEmpty == false) ? sessionID : nil
        guard validHost != nil || validSession != nil else { return [] }
        var stopped: [Int32] = []
        for entry in PCodeSessionInfo.liveHostEntries(in: directory, isAlive: isAlive) {
            let matchesHost = validHost != nil && entry.id == validHost
            let matchesSession = validSession != nil && !entry.sessionID.isEmpty && entry.sessionID == validSession
            guard matchesHost || matchesSession else { continue }
            signal(entry.pid)
            stopped.append(entry.pid)
        }
        return stopped
    }

    /// Remove `pane` and end its terminals (and its session host, unless quitting to restart).
    /// Not from inside one of their callbacks.
    func close(_ pane: PCodeSessionPane) {
        close(pane, stopHost: true)
    }

    func close(_ pane: PCodeSessionPane, stopHost: Bool) {
        peek.clearHover(paneID: pane.id)
        pendingTakenTasks.removeValue(forKey: pane.id)
        if statusGroupSticky?.key == PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id) {
            statusGroupSticky = nil
        }
        guard let index = panes.firstIndex(where: { $0 === pane }) else { return }
        if selected == pane.id {
            recordLastSeen(pane)
            cancelDwell()
        }
        panes.remove(at: index)
        PCodeParkedTranscripts.shared.remove(pane)
        let shouldStopHost = stopHost && !restarting
        let hostID = pane.hostID ?? pane.lastHostID ?? pane.hostStatus?.hostID ?? pane.launchHostID
        let sessionID = pane.sessionID
        if let shell = pane.shell { PCode.retire(shell) }
        if let surface = pane.surface { PCode.retire(surface) }
        pane.detachAgentHandlers()
        pane.composer?.stop()
        if shouldStopHost, Self.stopHost(hostID: hostID, sessionID: sessionID).isEmpty,
           let launchHostID = pane.launchHostID {
            // Closed before its host registered: it may still be importing, so
            // try the id the app gave it again once it has had time to appear.
            for delay in [2.0, 6.0] {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                    _ = Self.stopHost(hostID: launchHostID, sessionID: nil)
                }
            }
        }
        saveOpen()
        reloadHistory()
        if selected == pane.id {
            navigationGeneration &+= 1
            if panes.isEmpty {
                selected = nil
                showingDirectoryPicker = false
                launcherFocusTrigger += 1
            } else {
                let fallback = panes[min(index, panes.count - 1)]
                select(fallback, recordHistory: false)
                if !replayingNavigation { navigation.didFallBack(to: fallback.id) }
            }
        }
    }

    func pane(for surface: Ghostty.SurfaceView) -> PCodeSessionPane? {
        panes.first { $0.surface === surface }
    }

    func toggleInspector() {
        guard !showingDirectoryPicker else { return }
        if showingGlobalBrowser && !isGlobalBrowserPoppedOut {
            MainActor.assumeIsolated { dismissGlobalBrowser() }
            return
        }
        guard let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            if showingConductor && !isConductorPoppedOut {
                dismissConductor()
                // If Inspector was already open (just suppressed by docked Conductor),
                // dismissing Conductor reveals it without toggling it back off.
                if !pane.inspectorState.isOpen {
                    pane.inspectorState.toggle()
                }
                return
            }
            // Likewise an open inspector hidden behind `/btw`: ⌘I brings it back.
            if pane.inspectorState.isOpen, pane.composer?.btwDrawer.isOpen == true {
                pane.inspectorState.reveal()
                return
            }
            pane.inspectorState.toggle()
        }
    }

    func selectInspectorTab(_ tab: PCodeInspectorTab) {
        guard !showingDirectoryPicker else { return }
        if selectedPane == nil {
            if tab == .browser {
                MainActor.assumeIsolated { toggleGlobalBrowser() }
            }
            return
        }
        if showingGlobalBrowser && !isGlobalBrowserPoppedOut {
            MainActor.assumeIsolated { dismissGlobalBrowser() }
        }
        guard let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            dismissDockedConductorIfNeeded()
            pane.inspectorState.selectTab(tab)
        }
    }

    /// The conversation tree popup (`/tree`, ⌥⌘3) for the selected session.
    func showConversationTree() {
        guard !showingDirectoryPicker, !isGlobalBrowserFullWidth, let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            PCodeConversationTreePopup.present(for: pane, in: window, ghostty: ghostty)
        }
    }

    func toggleInspectorExpanded() {
        guard !showingDirectoryPicker else { return }
        if showingGlobalBrowser && !isGlobalBrowserPoppedOut {
            MainActor.assumeIsolated { dismissGlobalBrowser() }
            return
        }
        guard let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            dismissDockedConductorIfNeeded()
            pane.inspectorState.toggleExpanded()
        }
    }

    func openInspectorChanges(in pane: PCodeSessionPane) {
        select(pane)
        MainActor.assumeIsolated {
            dismissDockedConductorIfNeeded()
            pane.inspectorState.openChanges(scope: .session)
        }
    }

    func openQuickFilePicker() {
        guard !showingDirectoryPicker, !isGlobalBrowserFullWidth, let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            dismissDockedConductorIfNeeded()
            pane.flushDeferredInspectorEvents()
            pane.filesStore.ensureTreeAndIndexLoaded()
            pane.inspectorState.selectTab(.files)
            pane.inspectorState.isQuickOpenPresented = true
        }
    }

    func toggleShell() {
        guard !isGlobalBrowserFullWidth, let pane = selectedPane else { return }
        if pane.shell == nil {
            var config = Ghostty.SurfaceConfiguration()
            config.workingDirectory = pane.directory
            let profile = MainActor.assumeIsolated {
                PCodeBrowserSettingsStore.shared.defaultProfile(forProject: pane.projectPath)
            }
            let enableShims = MainActor.assumeIsolated {
                PCodeBrowserSettingsStore.shared.isTerminalOpenRoutingEnabled
            }
            var existingForShell = ProcessInfo.processInfo.environment
            let profileBrowser = PCodeProfileStore.shellVisibleBrowser(forProfileID: profile.id)
            if let profileBrowser,
               (existingForShell["BROWSER"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                existingForShell["BROWSER"] = profileBrowser
                config.environmentVariables["BROWSER"] = profileBrowser
            }
            let openURLEnv = PCodeOpenURLServer.terminalEnvironment(
                projectPath: pane.projectPath,
                profileID: profile.id,
                profileName: profile.name,
                paneID: pane.id,
                hostID: pane.composer?.hostID ?? pane.launchHostID,
                socketPath: PCodeOpenURLServer.shared.socketPath,
                enableShims: enableShims,
                pcodeBinaryPath: PCodeWorkspaceMode.cachedCommandPath,
                existingEnv: existingForShell,
                prependPath: false
            )
            for (key, value) in openURLEnv {
                config.environmentVariables[key] = value
            }
            guard let app = ghostty.app else { return }
            let shell = Ghostty.SurfaceView(app, baseConfig: config)
            PCode.applyColorScheme(to: shell)
            applyCurrentFontSize(to: shell)
            pane.setShell(shell)
        }
        pane.shellVisible.toggle()
        syncOcclusion()
        if pane.shellVisible, let shell = pane.shell {
            DispatchQueue.main.async { Ghostty.moveFocus(to: shell) }
        } else {
            DispatchQueue.main.async { pane.focusInput() }
        }
    }

    private func makePane(
        args: [String],
        directory: String,
        projectPath: String? = nil,
        sessionID: String?,
        existingHostID: String? = nil,
        fork: PCodeForkSpawnOptions? = nil,
        taskID: String? = nil,
        model: String = "",
        effort: String = "",
        initialInfo: PCodeSessionInfo? = nil,
        draftSource: PCodeComposerSession? = nil
    ) -> PCodeSessionPane? {
        let fm = FileManager.default
        let isDir: (String) -> Bool = { path in
            var flag: ObjCBool = false
            return fm.fileExists(atPath: path, isDirectory: &flag) && flag.boolValue
        }
        let resolvedDir: String
        let resolvedProject: String
        if isDir(directory) {
            resolvedDir = directory
            resolvedProject = projectPath ?? directory
        } else if let projectPath, isDir(projectPath) {
            resolvedDir = projectPath
            resolvedProject = projectPath
        } else {
            let home = Self.normalizePath(NSHomeDirectory())
            resolvedDir = home
            resolvedProject = home
        }
        if PCodeNativeComposer.enabled {
            return makeNativePane(
                directory: resolvedDir,
                projectPath: resolvedProject,
                sessionID: sessionID,
                existingHostID: existingHostID,
                fork: fork,
                taskID: taskID,
                model: model,
                effort: effort,
                initialInfo: initialInfo,
                draftSource: resolvedDir == directory ? draftSource : nil
            )
        }
        guard let app = ghostty.app else { return nil }
        var config = Ghostty.SurfaceConfiguration()
        let launch = PCodeWorkspaceMode.launchConfig(args, directory: resolvedDir)
        config.command = launch.command
        for (key, value) in launch.env where !PCodeProfileStore.credentialEnvKeys.contains(key) {
            config.environmentVariables[key] = value
        }
        for key in PCodeProfileStore.credentialEnvKeys {
            config.environmentVariables.removeValue(forKey: key)
        }
        for (key, value) in PCodeProfileStore.resolvedEnvironment(forProject: resolvedProject) {
            config.environmentVariables[key] = value
        }
        config.workingDirectory = resolvedDir
        // The pane's single surface runs pcode's editor-only host client (`PCodeDockCard`).
        config.environmentVariables["PCODE_EDITOR_ONLY"] = "1"
        // Tell pcode the native transcript renders the session, so it leaves out
        // the editor rows only a terminal needs (tool rows, live command previews).
        config.environmentVariables["PCODE_NATIVE_TRANSCRIPT"] = "1"
        // Suppress macOS `login(1)` "Last login:" banner in pcode session panes.
        config.environmentVariables["PCODE_HUSH_LOGIN"] = "1"
        // The id of the host pcode starts, known here before the host boots and
        // reports it, so closing the pane early still stops it. When attaching to an
        // existing host (`existingHostID`), track that host's ID instead of inventing one.
        let launchHostID = existingHostID ?? Self.newHostID()
        if existingHostID == nil {
            config.environmentVariables["PCODE_HOST_ID"] = launchHostID
        }
        let enableShims = MainActor.assumeIsolated {
            PCodeBrowserSettingsStore.shared.isTerminalOpenRoutingEnabled
        }
        var existingForShim = ProcessInfo.processInfo.environment
        existingForShim.merge(config.environmentVariables) { _, new in new }
        let openURLEnv = PCodeOpenURLServer.terminalEnvironment(
            projectPath: resolvedProject,
            socketPath: PCodeOpenURLServer.shared.socketPath,
            enableShims: enableShims,
            pcodeBinaryPath: PCodeWorkspaceMode.cachedCommandPath,
            existingEnv: existingForShim,
            prependPath: true
        )
        for (key, value) in openURLEnv {
            config.environmentVariables[key] = value
        }
        // pcode keeps its own startup errors on screen until Enter (`hold_failed_start`).
        config.waitAfterCommand = false
        let view = Ghostty.SurfaceView(app, baseConfig: config)
        PCodeStartupTrace.paneCreated(launch.command.hasPrefix("/usr/bin/env") ? "direct" : "login-shell fallback")
        view.pcodeSession = sessionID
        // A resumed session has a transcript to show while pcode starts (`PCodeStartupOverlay`).
        view.pcodeDock.bootCovered = sessionID != nil
        PCode.applyColorScheme(to: view)
        applyCurrentFontSize(to: view)
        let pane = PCodeSessionPane(
            surface: view,
            directory: resolvedDir,
            projectPath: resolvedProject,
            sessionID: sessionID,
            forkedFrom: fork?.sourceSessionID)
        pane.launchHostID = launchHostID
        return pane
    }

    /// A native-composer pane: no terminal; the host is spawned headless and the composer
    /// attaches to it over its socket (`PCodeComposerSession`).
    private func makeNativePane(
        directory: String,
        projectPath: String,
        sessionID: String?,
        existingHostID: String? = nil,
        fork: PCodeForkSpawnOptions? = nil,
        taskID: String? = nil,
        model: String = "",
        effort: String = "",
        initialInfo: PCodeSessionInfo? = nil,
        draftSource: PCodeComposerSession? = nil
    ) -> PCodeSessionPane {
        let launchHostID = existingHostID ?? Self.newHostID()
        let savedInfo = initialInfo
            ?? sessionID.flatMap { historyByID[$0] }
            ?? fork.flatMap { historyByID[$0.sourceSessionID] }
        var seed = PCodeSessionSeed.load(
            directory: directory,
            projectPath: projectPath,
            info: savedInfo
        )
        // Forking from an earlier turn must not display the source session's full-conversation context.
        if fork?.turnID != nil {
            seed.context = ""
        }
        // A task's own model (the host starts with it too): shown before the host reports.
        if !model.isEmpty {
            if model != savedInfo?.model {
                seed.rateLimitFallbackFrom = ""
            }
            if model.hasPrefix("team:") {
                let teamName = String(model.dropFirst("team:".count))
                let resolvedTeam = PCodeModelTeamInfo.loadTeamsFromDisk().first { $0.name == teamName }
                seed.team = resolvedTeam
                seed.model = resolvedTeam?.lead ?? model
            } else {
                if model != savedInfo?.model {
                    seed.team = nil
                }
                seed.model = model
            }
            seed.effort = PCodeSessionSeed.effort(forModel: seed.model, workspace: directory, projectPath: projectPath)
        }
        // A task's own effort: the host applies it to this session only.
        if !effort.isEmpty, PCodeSessionSeed.supportsEffort(model: seed.model) {
            seed.effort = effort
        }
        let session = PCodeComposerSession(
            directory: directory, resumeSessionID: sessionID, launchHostID: launchHostID,
            existingHostID: existingHostID, fork: fork, taskID: taskID, projectPath: projectPath,
            seed: seed)
        let pane = PCodeSessionPane(
            composer: session, directory: directory, projectPath: projectPath,
            sessionID: sessionID, restoringHost: existingHostID != nil,
            forkedFrom: fork?.sourceSessionID)
        pane.launchHostID = launchHostID
        session.onSessionReported = { [weak self, weak pane] sessionID, hostID in
            guard let self, let pane else { return }
            self.sessionReported(pane, sessionID: sessionID, hostID: hostID)
        }
        session.onCloseRequested = { [weak self, weak pane] in
            guard let self, let pane else { return }
            self.close(pane)
        }
        session.onBtwWillOpen = { [weak self, weak pane] explicit in
            guard let self, let pane else { return true }
            return MainActor.assumeIsolated { self.btwWillOpen(in: pane, explicit: explicit) }
        }
        // Apply the checkout before spawning so the project's default host never starts.
        draftSource?.moveDraft(to: session)
        session.start()
        return pane
    }

    /// A fresh host id in pcode's format (`new_host_id`: 8 lowercase hex digits).
    static func newHostID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    }

    // MARK: Workspace-Wide Font Scaling

    /// Every live Ghostty terminal surface owned by the workspace (editors, shells, and overlays).
    private var allLiveSurfaces: [Ghostty.SurfaceView] {
        var result = panes.flatMap(\.surfaces)
        for pane in panes {
            if let overlay = pane.surface?.existingPCodePopup?.slot?.surface,
               !result.contains(where: { $0 === overlay }) {
                result.append(overlay)
            }
        }
        if let overlay = PCode.keyboardOverlay(in: window), !result.contains(where: { $0 === overlay }) {
            result.append(overlay)
        }
        return result
    }

    /// Apply the current `PCodeTypography.shared` delta (relative to `defaultSize`) to a newly created surface.
    func applyCurrentFontSize(to view: Ghostty.SurfaceView) {
        guard let surface = view.surface else { return }
        let delta = Int((PCodeTypography.shared.size - PCodeTypography.defaultSize).rounded())
        if delta > 0 {
            ghostty.changeFontSize(surface: surface, .increase(delta))
        } else if delta < 0 {
            ghostty.changeFontSize(surface: surface, .decrease(-delta))
        }
    }

    private func applyFontSizeDelta(_ delta: Int, reset: Bool = false) {
        for view in allLiveSurfaces {
            guard let surface = view.surface else { continue }
            if reset {
                ghostty.changeFontSize(surface: surface, .reset)
            } else if delta > 0 {
                ghostty.changeFontSize(surface: surface, .increase(delta))
            } else if delta < 0 {
                ghostty.changeFontSize(surface: surface, .decrease(-delta))
            }
        }
    }

    func increaseFontSize() {
        PCodeTypography.shared.increaseSize()
    }

    func decreaseFontSize() {
        PCodeTypography.shared.decreaseSize()
    }

    func resetFontSize() {
        let wasDefault = PCodeTypography.shared.size == PCodeTypography.defaultSize
        PCodeTypography.shared.resetSize()
        if wasDefault {
            applyFontSizeDelta(0, reset: true)
        }
    }

    private func surfaceClosed(_ view: Ghostty.SurfaceView, processAlive: Bool) {
        if let pane = panes.first(where: { $0.shell === view }) {
            pane.shellVisible = false
            pane.setShell(nil)
            view.freeSurface()
            pane.focusInput()
            return
        }
        guard let pane = panes.first(where: { $0.surface === view }) else { return }
        guard processAlive, let window = view.window ?? NSApp.keyWindow else { return close(pane) }
        let alert = NSAlert()
        alert.messageText = "Close this session?"
        alert.informativeText = "pcode is still running in it. The session is saved and can be reopened from the sidebar."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self, weak pane] response in
            guard response == .alertFirstButtonReturn, let self, let pane else { return }
            self.close(pane)
        }
    }

    private func saveOpen() {
        guard !restarting else { return }
        UserDefaults.standard.set(panes.compactMap(\.sessionID) + dormant.map(\.id), forKey: Self.openKey)
        let hostPanes = panes.compactMap { pane -> SavedHostPane? in
            guard pane.sessionID == nil, let composer = pane.composer,
                  let hostID = composer.hostID ?? pane.hostID else { return nil }
            return SavedHostPane(hostID: hostID, directory: pane.directory, projectPath: pane.projectPath)
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(hostPanes), forKey: Self.openHostsKey)
    }

    /// Remember the shown session, for `restore` to show again.
    private func saveSelected() {
        guard !restarting, let id = selectedPane?.sessionID else { return }
        UserDefaults.standard.set(id, forKey: Self.selectedKey)
    }

    /// Whether the app is quitting to restart (`PCodeRestart`): the saved
    /// open sessions and selection are kept as they were when it began,
    /// while pcode in each pane exits and the panes close.
    private(set) var restarting = false

    /// Save what is open and shown, then stop saving until the app quits.
    /// The sessions are marked as restarting, for the relaunched app to
    /// wait for their hosts (`PCodeSessionInfo.awaitRestarted`).
    func beginRestart() {
        MainActor.assumeIsolated { browserRegistry.flush() }
        saveOpen()
        saveSelected()
        let defaults = UserDefaults.standard
        defaults.set(panes.compactMap(\.sessionID), forKey: Self.restartIDsKey)
        defaults.set(Date(), forKey: Self.restartTimeKey)
        restarting = true
    }

    private static let restartIDsKey = "PCodeWorkspaceRestartIDs"
    private static let restartTimeKey = "PCodeWorkspaceRestartTime"

    /// The sessions a recent Restart Pcode moved to hosts. A marker older
    /// than the restart could take (the relaunch failed, and Pcode was
    /// opened by hand much later) is ignored.
    private static func restartMarker() -> [String] {
        let defaults = UserDefaults.standard
        guard let time = defaults.object(forKey: restartTimeKey) as? Date,
              abs(time.timeIntervalSinceNow) < 600 else { return [] }
        return defaults.stringArray(forKey: restartIDsKey) ?? []
    }

    private static func clearRestartMarker() {
        UserDefaults.standard.removeObject(forKey: restartIDsKey)
        UserDefaults.standard.removeObject(forKey: restartTimeKey)
    }
}

/// Pure geometry helpers for the workspace sidebar's width bounds and auto-hide hit zones.
enum PCodeSidebarLayout {
    static let defaultWidth: CGFloat = 250
    static let minWidth: CGFloat = 200
    static let maxWidth: CGFloat = 500
    /// Minimum width reserved for the session pane when resizing the sidebar.
    static let minDetailWidth: CGFloat = 360
    /// Width of the left-edge hot zone that reveals the auto-hidden sidebar.
    static let revealEdgeWidth: CGFloat = 10
    /// Extra margin past the revealed sidebar's right edge so resizing doesn't trigger a hide.
    static let hideGraceMargin: CGFloat = 12
    /// Bounds for user-dragged folder section heights in the sidebar.
    static let minFolderHeight: CGFloat = 44
    /// Sanity ceiling for persisted/unmeasured folder heights (consistent across storage and reload).
    static let maxFolderHeight: CGFloat = 4000
    /// Dragging within this many points of a folder's full content height snaps back to auto-fit.
    static let folderAutoFitSnapTolerance: CGFloat = 4
    /// A session row's horizontal padding, status-dot slot, and gap before the title.
    static let rowPadding: CGFloat = 6
    static let rowStatusSlot: CGFloat = 12
    static let rowStatusGap: CGFloat = 6
    /// Where a row's title starts; "Show more" and the Backlog footer align to it.
    static let rowTitleInset: CGFloat = rowPadding + rowStatusSlot + rowStatusGap

    /// Which edges of a scrolled folder section fade.
    struct EdgeFades: Equatable {
        var top = false
        var bottom = false
    }

    /// Result of dragging a folder section's bottom resize handle to a proposed height.
    enum FolderResizeOutcome: Equatable {
        /// Cap the section at `height` (strictly below the folder's full content height).
        case custom(CGFloat)
        /// Full content fits (dragged to or past content height, or too short to resize).
        case autoFit
    }

    /// Allowed drag directions for a vertical folder resize handle, used to pick the macOS cursor.
    enum FolderResizeCursorDirection: Equatable {
        case both
        /// At full content height: can only drag up to shrink.
        case upOnly
        /// At minimum height: can only drag down to expand.
        case downOnly
    }

    /// The edges of a scrolled folder section with rows past them. `contentFrame` is the
    /// rows' frame in the scroll view's coordinate space. When `contentHeight` is known,
    /// sections whose full content fits never show fades even before scroll geometry updates.
    static func edgeFades(
        contentFrame: CGRect,
        contentHeight: CGFloat = 0,
        viewportHeight: CGFloat
    ) -> EdgeFades {
        if contentHeight > 0 && contentHeight <= viewportHeight + 1 {
            return EdgeFades(top: false, bottom: false)
        }
        if contentHeight > viewportHeight + 1 {
            let effectiveMaxY = contentFrame == .zero
                ? contentHeight
                : max(contentFrame.maxY, contentFrame.minY + contentHeight)
            return EdgeFades(top: contentFrame.minY < -1, bottom: effectiveMaxY > viewportHeight + 1)
        }
        return EdgeFades(top: contentFrame.minY < -1, bottom: contentFrame.maxY > viewportHeight + 1)
    }

    static func clampedFolderHeight(_ proposed: CGFloat, maxHeight: CGFloat? = nil) -> CGFloat {
        let upper: CGFloat
        if let maxHeight, maxHeight.isFinite, maxHeight > 0 {
            upper = min(maxFolderHeight, maxHeight)
        } else {
            upper = maxFolderHeight
        }
        let lower = min(minFolderHeight, upper)
        guard proposed.isFinite, proposed > 0 else { return lower }
        return min(upper, max(lower, proposed))
    }

    /// Whether a folder with the given natural content height has enough room to be resized.
    /// Folders at or near `minFolderHeight` cannot shrink meaningfully and must never expand into empty space.
    static func canResizeFolder(contentHeight: CGFloat) -> Bool {
        contentHeight.isFinite && contentHeight > minFolderHeight + folderAutoFitSnapTolerance
    }

    /// Visible height of a folder section with a user-set height cap.
    /// Once `contentHeight` is measured, never exceeds it, so collapsing subsections or closing
    /// sessions auto-shrinks the section instead of leaving empty space.
    static func effectiveFolderHeight(customHeight: CGFloat, contentHeight: CGFloat) -> CGFloat {
        let candidate = customHeight.isFinite && customHeight > 0 ? customHeight : minFolderHeight
        guard contentHeight.isFinite, contentHeight > 0 else {
            return clampedFolderHeight(candidate)
        }
        let lower = min(minFolderHeight, contentHeight)
        return min(contentHeight, max(lower, candidate))
    }

    /// Resolve a drag target height against a folder's measured natural content height.
    /// Never exceeds `contentHeight`, and snaps back to `.autoFit` when dragged to (within
    /// `folderAutoFitSnapTolerance`) or past the full content height.
    static func resolvedFolderResize(
        proposedHeight: CGFloat,
        contentHeight: CGFloat
    ) -> FolderResizeOutcome {
        guard contentHeight.isFinite, contentHeight > 0 else {
            return .custom(clampedFolderHeight(proposedHeight))
        }
        guard canResizeFolder(contentHeight: contentHeight) else {
            return .autoFit
        }
        guard proposedHeight.isFinite, proposedHeight > 0 else {
            return .custom(minFolderHeight)
        }
        if proposedHeight >= contentHeight - folderAutoFitSnapTolerance {
            return .autoFit
        }
        return .custom(max(minFolderHeight, proposedHeight))
    }

    /// Cursor direction for a resizable folder's bottom handle based on its visible vs full content height.
    static func folderResizeCursorDirection(
        visibleHeight: CGFloat,
        contentHeight: CGFloat
    ) -> FolderResizeCursorDirection {
        guard canResizeFolder(contentHeight: contentHeight) else { return .both }
        let atTop = visibleHeight <= minFolderHeight + 0.5
        let atBottom = visibleHeight >= contentHeight - 0.5
        if atBottom && !atTop { return .upOnly }
        if atTop && !atBottom { return .downOnly }
        return .both
    }

    /// How wide session search draws: room for snippets, never narrower than the sidebar,
    /// and leaving some of the session showing.
    static func searchWidth(_ sidebarWidth: CGFloat, totalWidth: CGFloat) -> CGFloat {
        max(sidebarWidth, min(searchPanelWidth, totalWidth - searchMinDetailWidth))
    }
    static let searchPanelWidth: CGFloat = 480
    static let searchMinDetailWidth: CGFloat = 200

    static func clampedWidth(_ proposed: CGFloat, totalWidth: CGFloat) -> CGFloat {
        let candidate = (proposed.isFinite && proposed > 0) ? proposed : defaultWidth
        let upper: CGFloat = totalWidth > 0
            ? max(minWidth, min(maxWidth, totalWidth - minDetailWidth))
            : maxWidth
        return min(upper, max(minWidth, candidate))
    }

    static func shouldReveal(at point: CGPoint, in contentBounds: CGRect) -> Bool {
        guard contentBounds.width > 0, contentBounds.height > 0 else { return false }
        return point.x >= contentBounds.minX
            && point.x <= contentBounds.minX + revealEdgeWidth
            && point.y >= contentBounds.minY
            && point.y <= contentBounds.maxY
    }

    static func isInsideRevealedZone(at point: CGPoint, in contentBounds: CGRect, sidebarWidth: CGFloat) -> Bool {
        guard contentBounds.width > 0, contentBounds.height > 0 else { return false }
        return point.x >= contentBounds.minX
            && point.x <= contentBounds.minX + sidebarWidth + hideGraceMargin
            && point.y >= contentBounds.minY
            && point.y <= contentBounds.maxY
    }
}

/// The workspace's app-wide shortcuts as hidden buttons, each on its `PCodeShortcutStore`
/// chord. Several also back a menu item, whose key equivalent alone misses the chord once
/// the composer has the keyboard.
private struct PCodeWorkspaceShortcutKeys: View {
    let workspace: PCodeWorkspace
    let boardEnabled: Bool
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared

    var body: some View {
        Group {
            key(.toggleShell) { workspace.toggleShell() }
            key(.openProject) { workspace.openDirectoryPicker() }
            key(.openInEditor) { workspace.openSelectedInEditor() }
            key(.findSession) { workspace.beginSessionSearch() }
            key(.forkSession) { workspace.presentForkSheetForSelectedPane() }
            key(.toggleSidebarAutoHide) { workspace.toggleSidebarAutoHide() }
            key(.toggleInspector) { workspace.toggleInspector() }
            key(.inspectorFiles) { workspace.selectInspectorTab(.files) }
            key(.inspectorActivity) { workspace.selectInspectorTab(.activity) }
            key(.conversationTree) { workspace.showConversationTree() }
            key(.inspectorBrowser) { workspace.selectInspectorTab(.browser) }
            key(.findBrowserTab) { workspace.showBrowserPalette(.tabs) }
            key(.toggleGlobalBrowser) { workspace.toggleGlobalBrowser() }
            key(.toggleConductor) { workspace.toggleConductor() }
            key(.quickOpenFile) { workspace.openQuickFilePicker() }
            key(.expandInspector) { workspace.toggleInspectorExpanded() }
        }
        Group {
            key(.modelPicker) { workspace.openModelPickerForActiveOrPeek() }
            key(.effortUp) { workspace.adjustEffortForActiveOrPeek(1) }
            key(.effortDown) { workspace.adjustEffortForActiveOrPeek(-1) }
            key(.togglePlan) { workspace.togglePlanForActiveOrPeek() }
            key(.usage) { workspace.toggleUsagePopover() }
            key(.toggleUnread) { workspace.toggleSelectedUnread() }
            if boardEnabled {
                key(.toggleBoard) { workspace.toggleBoard() }
                key(.quickAddTask) { workspace.openQuickAddTask() }
            }
        }
    }

    private func key(_ action: PCodeShortcutAction, _ perform: @escaping () -> Void) -> some View {
        Button("", action: perform)
            .pcodeShortcut(action, store: shortcuts)
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct PCodeWorkspaceView: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var workspace: PCodeWorkspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// `workspace.sidebarWidth` when the current resize drag began.
    @State private var sidebarDragStart: CGFloat?
    @State private var sidebarHandleHovered = false
    @State private var projectSettingsGroup: PCodeProjectGroup?
    @StateObject private var folderDrag = PCodeSidebarFolderDragState()
    @ObservedObject private var taskBoard = PCodeTaskBoardVisibility.shared

    // A plain stack, not NavigationSplitView, and no toolbar: on macOS 26+
    // those lay glass (blur sampled every frame) over the terminal, which is
    // a scroll view, and make the window composite translucent layers.
    var body: some View {
        VStack(spacing: 0) {
            PCodeWindowTitleBar(workspace: workspace)
                .sheet(item: Binding(
                    get: { workspace.browserPalette.flatMap { $0.poppedOut ? nil : $0 } },
                    set: { if $0 == nil { workspace.browserPalette = nil } }
                )) { request in
                    PCodeBrowserPaletteView(
                        workspace: workspace, registry: workspace.browserRegistry, pane: nil, mode: request.mode,
                        newTabProject: workspace.isGlobalBrowserFullWidth || workspace.showingBoard
                            ? nil : workspace.browserCurrentProjectPath
                    ) {
                        workspace.browserPalette = nil
                    }
                }
                .zIndex(10)
            ZStack(alignment: .top) {
                GeometryReader { geometry in
                    let totalWidth = geometry.size.width
                    let sidebarWidth = workspace.effectiveSidebarWidth(in: totalWidth)
                    // Search widens the sidebar over the session (whose inset stays put,
                    // so nothing reflows) to give result snippets room.
                    let panelWidth = workspace.sessionSearchActive
                        ? PCodeSidebarLayout.searchWidth(sidebarWidth, totalWidth: totalWidth)
                        : sidebarWidth
                    let sidebarVisible = workspace.sidebarVisible
                    let detailLeadingInset: CGFloat = sidebarVisible
                        ? sidebarWidth
                        : PCodeChromeStyle.panelOuterInset
                    let frameBackground = PCodeChromeStyle.frameBackground(
                        for: NSColor(ghostty.config.backgroundColor)
                    )
                    ZStack(alignment: .leading) {
                        // Snap detailPane straight to its target width/position so transcript
                        // reflow and terminal resize happen once instead of jumping through
                        // intermediate widths while the sidebar animates.
                        detailPane
                            .modifier(PCodeNavigationTransition(workspace: workspace))
                            .padding(.leading, detailLeadingInset)
                            .padding(.trailing, PCodeChromeStyle.panelOuterInset)
                            .padding(.bottom, PCodeChromeStyle.panelOuterInset)

                        ZStack(alignment: .leading) {
                            if sidebarVisible {
                                ZStack(alignment: .trailing) {
                                    PCodeSidebarHost(
                                        workspace: workspace,
                                        ghostty: ghostty,
                                        folderDrag: folderDrag,
                                        onEditProjectSettings: { projectSettingsGroup = $0 }
                                    )
                                    .frame(width: panelWidth)

                                    if sidebarHandleHovered || sidebarDragStart != nil {
                                        Capsule(style: .continuous)
                                            .fill(PCodeChromeStyle.activeResizeIndicatorColor())
                                            .frame(width: 2)
                                            .padding(.vertical, 12)
                                            .allowsHitTesting(false)
                                    }
                                }
                                .frame(width: panelWidth, height: geometry.size.height)
                                .transition(reduceMotion ? .opacity : .move(edge: .leading))
                            }
                        }
                        .frame(
                            width: panelWidth,
                            height: geometry.size.height,
                            alignment: .leading
                        )
                        .clipped()
                        .allowsHitTesting(sidebarVisible)
                        .accessibilityHidden(!sidebarVisible)
                        .zIndex(2)
                        .animation(PCodeMotion.panel(reduceMotion: reduceMotion), value: sidebarVisible)
                        .animation(PCodeMotion.panel(reduceMotion: reduceMotion), value: workspace.sessionSearchActive)
                        .onChange(of: sidebarVisible) { visible in
                            if visible {
                                workspace.scheduleSidebarHideIfPointerOutside()
                            } else {
                                workspace.isSidebarDropTargeted = false
                                folderDrag.end()
                                workspace.peek.clearHoverAndUnpinned()
                            }
                        }

                        // Mounted above both sidebar and detailPane so Ghostty's NSView
                        // never steals cursor tracking from the resize hit zone. Hidden while
                        // searching: it would sit in the middle of the widened panel.
                        if sidebarVisible && !workspace.sessionSearchActive {
                            PCodeResizeHandle(
                                orientation: .horizontal,
                                onHover: { sidebarHandleHovered = $0 },
                                onDoubleClick: { workspace.resetSidebarWidth() },
                                onDragStart: {
                                    sidebarDragStart = sidebarWidth
                                    workspace.isResizingSidebar = true
                                },
                                onDragChanged: { delta in
                                    let start = sidebarDragStart ?? sidebarWidth
                                    workspace.sidebarWidth = PCodeSidebarLayout.clampedWidth(
                                        start + delta,
                                        totalWidth: totalWidth
                                    )
                                },
                                onDragEnded: {
                                    sidebarDragStart = nil
                                    workspace.isResizingSidebar = false
                                    workspace.scheduleSidebarHideIfPointerOutside()
                                }
                            )
                            .frame(width: 11)
                            .offset(x: sidebarWidth - 5)
                            .zIndex(5)
                        }
                    }
                    .background(frameBackground, ignoresSafeAreaEdges: [])
                }

                let showingDirectoryOverlay = workspace.showingDirectoryPicker && workspace.selectedPane != nil

                // Each overlay owns its own ZStack, hit-testing gate, and scoped animation so
                // dismissing overlays never leak animations into `sidebar`/`detailPane`, never
                // swallow clicks during fade-out, and preserve strict z-ordering.
                ZStack(alignment: .top) {
                    if showingDirectoryOverlay {
                        Color.black.opacity(0.32)
                            .ignoresSafeArea()
                            .onTapGesture { workspace.dismissDirectoryPicker() }
                            .transition(.opacity)

                        PCodeProjectLauncher(workspace: workspace, mode: .overlay)
                            .transition(PCodeMotion.modalTransition(reduceMotion: reduceMotion))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(showingDirectoryOverlay)
                .animation(
                    PCodeMotion.overlay(isOpen: showingDirectoryOverlay, reduceMotion: reduceMotion),
                    value: showingDirectoryOverlay
                )
                .zIndex(22)

                ZStack(alignment: .top) {
                    if workspace.showingQuickAddTask {
                        Color.black.opacity(0.32)
                            .ignoresSafeArea()
                            .onTapGesture { workspace.showingQuickAddTask = false }
                            .transition(.opacity)

                        PCodeQuickAddTaskOverlay(
                            workspace: workspace,
                            initialProjectPath: workspace.quickAddProjectPath ?? workspace.effectiveBoardProjectPath,
                            onDismiss: { workspace.showingQuickAddTask = false }
                        )
                        .transition(PCodeMotion.modalTransition(reduceMotion: reduceMotion))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(workspace.showingQuickAddTask)
                .animation(
                    PCodeMotion.overlay(isOpen: workspace.showingQuickAddTask, reduceMotion: reduceMotion),
                    value: workspace.showingQuickAddTask
                )
                .zIndex(24)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        // Keep workspace keyboard shortcuts mounted even when the sidebar is auto-hidden.
        .background { PCodeWorkspaceShortcutKeys(workspace: workspace, boardEnabled: taskBoard.enabled) }
        .onChange(of: taskBoard.enabled) { enabled in
            // Its entry points just disappeared, so don't leave the board up with no way out.
            if !enabled {
                workspace.closeBoard()
                workspace.showingQuickAddTask = false
            }
        }
        .onAppear {
            folderDrag.onDraggingChanged = { [weak workspace] dragging in
                workspace?.isDraggingFolder = dragging
            }
            workspace.peek.startMonitoring()
            workspace.startSidebarMonitoring()
        }
        .onDisappear {
            folderDrag.end()
            folderDrag.onDraggingChanged = nil
            workspace.peek.stopMonitoring()
            workspace.stopSidebarMonitoring()
        }
        .sheet(item: $projectSettingsGroup) { group in
            PCodeProjectSettingsSheet(
                projectName: group.name,
                projectPath: group.path,
                onDismiss: { projectSettingsGroup = nil }
            )
        }
        .sheet(item: $workspace.editingTask) { target in
            PCodeTaskDetailSheet(
                workspace: workspace,
                projectPath: target.projectPath,
                task: target.task,
                startInEditMode: target.startInEditMode,
                onDismiss: { workspace.editingTask = nil }
            )
            .environmentObject(ghostty)
        }
        .sheet(item: $workspace.editingSchedule) { target in
            PCodeScheduleSheet(workspace: workspace, target: target) { workspace.editingSchedule = nil }
        }
        .sheet(isPresented: $workspace.showingArchivedSessions) {
            PCodeArchivedSessionsSheet(workspace: workspace)
        }
    }

    private var detailPane: some View {
        GeometryReader { proxy in
            let totalWidth = proxy.size.width
            let conductorVisible = workspace.showingConductor && !workspace.isConductorPoppedOut
            let conductorUseOverlay = PCodeConductorLayout.shouldUseOverlay(totalWidth: totalWidth)
            let conductorIsSplit = conductorVisible && !conductorUseOverlay
            let conductorIsOverlay = conductorVisible && conductorUseOverlay
            // Size and style the card from the layout mode alone (not ANDed with visibility),
            // so a closing overlay card keeps its width and shadow while it slides out.
            let conductorCardWidth = PCodeConductorLayout.cardWidth(
                in: totalWidth,
                fraction: workspace.conductorWidthFraction,
                isOverlay: conductorUseOverlay
            )

            let panelIsDark = !NSColor(ghostty.config.backgroundColor).isLightColor

            ZStack(alignment: .trailing) {
                HStack(spacing: 0) {
                    ZStack {
                        if workspace.showingBoard {
                            PCodeBoardView(workspace: workspace)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .pcodeInsetPanel(
                                    background: ghostty.config.backgroundColor,
                                    isDark: panelIsDark
                                )
                        } else if workspace.showingGlobalBrowser && !workspace.isGlobalBrowserPoppedOut {
                            PCodeGlobalBrowserView(
                                workspace: workspace,
                                store: workspace.displayedBrowserStore
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .pcodeInsetPanel(
                                background: ghostty.config.backgroundColor,
                                isDark: panelIsDark
                            )
                        } else if let pane = workspace.selectedPane {
                            // Keep `PCodeInspectorSplit` outside `.id(pane.id)` and completely unwrapped at
                            // rest so Metal surfaces, transcript scroll views, and WKWebView pay zero mask/
                            // shadow compositor overhead. Scope the transient Peek -> Active reveal strictly
                            // to the main session pane so it never sweeps across the right inspector/activity panel.
                            PCodeInspectorSplit(pane: pane, suppressInspector: conductorVisible) {
                                ZStack {
                                    PCodeSessionPaneView(pane: pane, showInspector: false, canOpenInspector: true)
                                        .environment(\.pcodeWorkspace, workspace)
                                        .id(pane.id)

                                    if let activePromotion = workspace.peekPromotion, activePromotion.matches(pane: pane) {
                                        let bgNSColor = NSColor(ghostty.config.backgroundColor)
                                        let leftPaneWidth = conductorIsSplit
                                            ? max(1, totalWidth - PCodeConductorLayout.reservedSplitWidth(cardWidth: conductorCardWidth))
                                            : totalWidth
                                        PCodePeekRevealOverlay(
                                            token: activePromotion.token,
                                            detailWidth: leftPaneWidth,
                                            wasTerminalPane: activePromotion.wasTerminalPane,
                                            surfaceBackground: bgNSColor,
                                            showsOuterVeil: !activePromotion.wasTerminalPane,
                                            startCornerRadius: activePromotion.wasTerminalPane ? 4 : 12,
                                            reduceMotion: reduceMotion,
                                            onComplete: {
                                                workspace.clearPeekPromotion(token: activePromotion.token)
                                            }
                                        )
                                        .allowsHitTesting(false)
                                    }
                                }
                            }
                            .modifier(PCodeDetailCoverage(
                                peek: workspace.peek,
                                coveredByPanel: conductorIsOverlay
                                    || workspace.showingDirectoryPicker
                                    || workspace.showingQuickAddTask))
                            .environment(\.pcodeWorkspace, workspace)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            PCodeProjectLauncher(workspace: workspace, mode: .inline)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .pcodeInsetPanel(
                                    background: ghostty.config.backgroundColor,
                                    isDark: panelIsDark
                                )
                        }

                        PCodePeekOverlay(
                            workspace: workspace,
                            peek: workspace.peek,
                            resolveLivePane: { paneID in
                                guard paneID != workspace.selected, paneID != workspace.alongsideID else { return nil }
                                return workspace.panes.first { $0.id == paneID }
                            },
                            onForkFromTurn: { target, turnID, turnNumber, excerpt in
                                MainActor.assumeIsolated {
                                    workspace.presentForkSheet(
                                        forPeek: target, turnID: turnID, turnNumber: turnNumber, promptExcerpt: excerpt)
                                }
                            },
                            onWakeAndInteract: { target, action in
                                workspace.wakePeekTarget(target, action: action)
                            }
                        ) { target in
                            workspace.openPeekTarget(target)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if !workspace.showingBoard, !workspace.isGlobalBrowserFullWidth,
                       let side = workspace.alongsidePane {
                        Divider()
                        VStack(spacing: 0) {
                            HStack {
                                Text(workspace.peekTarget(for: side).title).lineLimit(1)
                                Spacer()
                                Button { workspace.select(side) } label: {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                }.help("Show as Main Session")
                                Button {
                                    workspace.dismissAlongside()
                                } label: { Image(systemName: "xmark") }.help("Dismiss Split")
                            }
                            .buttonStyle(.borderless)
                            .padding(8)
                            PCodeSessionPaneView(pane: side, showInspector: false)
                                .environment(\.pcodeWorkspace, workspace)
                                .id(side.id)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }

                    if conductorIsSplit {
                        Color.clear
                            .frame(width: PCodeConductorLayout.reservedSplitWidth(cardWidth: conductorCardWidth))
                            .frame(maxHeight: .infinity)
                            .allowsHitTesting(false)
                    }
                }

                PCodeConductorSidePanel(
                    workspace: workspace,
                    totalWidth: totalWidth,
                    cardWidth: conductorCardWidth,
                    isOverlay: conductorUseOverlay
                )

                PCodeUsageCardHost(
                    workspace: workspace,
                    pane: workspace.selectedPane,
                    detailSize: proxy.size,
                    conductorVisible: conductorVisible
                )

                PCodeInAppNotificationOverlay(watcher: workspace.notificationWatcher)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { workspace.detailSize = proxy.size }
            .onChange(of: proxy.size) { workspace.detailSize = $0 }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A help string without its trailing shortcut, e.g. "Browser (⌥⌘G)" -> "Browser".
    static func accessibilityLabel(fromHelp help: String) -> String {
        guard help.hasSuffix(")"), let open = help.lastIndex(of: "(") else { return help }
        return help[..<open].trimmingCharacters(in: .whitespaces)
    }
}

/// Hosts the sidebar in its own `NSHostingView` with `sizingOptions = []`. Isolating its
/// `ViewGraph` and `AccessibilityViewGraph` from `PCodeWorkspaceView` keeps layout passes
/// in `detailPane` (composer, transcript, inspector) from walking every sidebar row's
/// accessibility focus responders, and vice versa. Reads `workspace.windowVisibility`
/// directly inside its own root so `PCodeWorkspaceView` doesn't invalidate on focus changes,
/// and inherits `colorScheme` natively from the window's effective appearance.
private struct PCodeSidebarHost: NSViewRepresentable {
    let workspace: PCodeWorkspace
    let ghostty: Ghostty.App
    let folderDrag: PCodeSidebarFolderDragState
    let onEditProjectSettings: (PCodeProjectGroup) -> Void

    final class Coordinator {
        var onEditProjectSettings: (PCodeProjectGroup) -> Void

        init(onEditProjectSettings: @escaping (PCodeProjectGroup) -> Void) {
            self.onEditProjectSettings = onEditProjectSettings
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onEditProjectSettings: onEditProjectSettings)
    }

    func makeNSView(context: Context) -> NSHostingView<PCodeSidebarHostRoot> {
        let coordinator = context.coordinator
        let root = PCodeSidebarHostRoot(
            workspace: workspace,
            ghostty: ghostty,
            folderDrag: folderDrag,
            onEditProjectSettings: { coordinator.onEditProjectSettings($0) }
        )
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        return hosting
    }

    func updateNSView(_ nsView: NSHostingView<PCodeSidebarHostRoot>, context: Context) {
        context.coordinator.onEditProjectSettings = onEditProjectSettings
    }
}

private struct PCodeSidebarHostRoot: View {
    let workspace: PCodeWorkspace
    let ghostty: Ghostty.App
    let folderDrag: PCodeSidebarFolderDragState
    let onEditProjectSettings: (PCodeProjectGroup) -> Void

    var body: some View {
        PCodeWindowVisibilityReader(
            visibility: workspace.windowVisibility,
            content: PCodeSidebarView(
                workspace: workspace,
                folderDrag: folderDrag,
                onEditProjectSettings: onEditProjectSettings
            )
            .environmentObject(ghostty)
        )
    }
}

private struct PCodeChromeToggleStyle: ButtonStyle {
    let active: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(PCodeChromeHighlight(active: active, pressed: configuration.isPressed))
    }
}

private struct PCodeChromeHighlight: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false
    let active: Bool
    let pressed: Bool

    func body(content: Content) -> some View {
        let highlight = enabled && (hovering || pressed)
        return content
            .background {
                ZStack {
                    if active { Color.accentColor.opacity(0.16) }
                    if highlight { Color.primary.opacity(pressed ? 0.14 : 0.07) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(1)
            }
            .opacity(enabled ? 1 : 0.4)
            .onHover { hovering = $0 }
    }
}

private struct PCodeWorkspaceDestinations: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry
    let boardEnabled: Bool
    let compact: Bool

    var body: some View {
        let count = registry.entries.count
        let running = workspace.isConductorRunning
        let unread = workspace.unreadCount
        let status = [running ? "Running" : nil, unread > 0 ? PCodeUnread.countDescription(unread) : nil]
            .compactMap { $0 }.joined(separator: ", ")
        HStack(spacing: compact ? 0 : 2) {
            destination("Browser", symbol: "globe", active: workspace.showingGlobalBrowser || workspace.isGlobalBrowserPoppedOut,
                        help: PCodeShortcutAction.toggleGlobalBrowser.help("Browse all tabs") + " · " + PCodeShortcutAction.findBrowserTab.help("Find a tab"),
                        value: count == 0 ? "" : count == 1 ? "1 tab" : "\(count) tabs", count: count) {
                workspace.toggleGlobalBrowser()
            }
            if boardEnabled {
                destination("Board", symbol: "rectangle.split.3x1", active: workspace.showingBoard,
                            help: PCodeShortcutAction.toggleBoard.help("Toggle Task Board")) { workspace.toggleBoard() }
            }
            destination("Conductor", symbol: PCodeConductor.systemImage,
                        active: workspace.showingConductor || workspace.isConductorPoppedOut,
                        help: PCodeShortcutAction.toggleConductor.help("Conductor") + ": \(PCodeConductor.shortSummary)",
                        value: status, running: running, unread: unread > 0) { workspace.toggleConductor() }
        }
    }

    private func destination(_ title: String, symbol: String, active: Bool, help: String,
                             value: String = "", count: Int = 0, running: Bool = false, unread: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(compact ? PCodeChromeStyle.titleBarIconFont : .system(size: 13, weight: .medium))
                    .frame(width: compact ? PCodeDestinationLayout.toggleWidth : nil,
                           height: compact ? PCodeChromeStyle.titleBarControlHeight : 16)
                    .overlay(alignment: .topTrailing) {
                        if unread && !active {
                            Circle().fill(Color.accentColor)
                                .frame(width: 5, height: 5)
                                .offset(x: compact ? -3 : 6, y: compact ? 3 : 0)
                        }
                    }
                    .overlay(alignment: compact ? .bottomTrailing : .leading) {
                        if count > 0 {
                            let badge = Text(count > 99 ? "99+" : "\(count)")
                                .font(.system(size: compact ? 8 : 9, weight: .medium).monospacedDigit())
                                .fixedSize()
                            if compact {
                                badge.padding(.horizontal, 2).background(.regularMaterial, in: Capsule())
                            } else {
                                badge.offset(x: 18)
                            }
                        }
                    }
                if !compact {
                    Text(title).font(.system(size: 10.5, weight: .medium)).lineLimit(1)
                }
            }
            .frame(maxWidth: compact ? nil : .infinity, minHeight: compact ? nil : 40)
            .contentShape(Rectangle())
        }
        .modifier(DestinationStyle(compact: compact, active: active, running: running))
        .help(value.isEmpty ? help : "\(help) — \(value)")
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    /// Compact copies sit beside the title bar's own buttons, so they share its style;
    /// the labelled sidebar copies keep the sidebar's.
    private struct DestinationStyle: ViewModifier {
        let compact: Bool
        let active: Bool
        let running: Bool

        func body(content: Content) -> some View {
            if compact {
                content.buttonStyle(PCodeTitleBarButtonStyle(active: active, accented: running))
            } else {
                content
                    .foregroundStyle(active || running ? Color.accentColor : Color.primary.opacity(0.78))
                    .buttonStyle(PCodeChromeToggleStyle(active: active))
            }
        }
    }
}

/// Back-to-Sessions header shown at the top of the left sidebar while viewing the full Browser.
private struct PCodeBrowserSidebarHeader: View {
    @ObservedObject var workspace: PCodeWorkspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    private var accessibilityText: String {
        workspace.unreadCount > 0
            ? "Back to Sessions, \(PCodeUnread.countDescription(workspace.unreadCount))"
            : "Back to Sessions"
    }

    var body: some View {
        Button { workspace.dismissGlobalBrowser() } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hovering ? Color.primary : Color.secondary)
                    .offset(x: (!reduceMotion && hovering) ? -1.5 : 0)
                Text("Sessions")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(hovering ? Color.primary : Color.primary.opacity(0.84))
                Spacer(minLength: 4)
                if let badge = PCodeUnread.badgeLabel(workspace.unreadCount) {
                    Text(badge)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(BackRowButtonStyle(hovering: $hovering, reduceMotion: reduceMotion))
        .help(PCodeShortcutAction.toggleGlobalBrowser.help("Back to Sessions"))
        .accessibilityLabel(accessibilityText)
    }

    private struct BackRowButtonStyle: ButtonStyle {
        @Binding var hovering: Bool
        let reduceMotion: Bool

        func makeBody(configuration: Configuration) -> some View {
            let active = hovering || configuration.isPressed
            return configuration.label
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.13 : (hovering ? 0.07 : 0)))
                )
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active)
                .onHover { hovering = $0 }
                .onDisappear { hovering = false }
        }
    }
}

private struct PCodeSidebarView: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var workspace: PCodeWorkspace
    /// Redraw the hints that name a shortcut when the user rebinds it.
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared
    @ObservedObject var folderDrag: PCodeSidebarFolderDragState
    @ObservedObject private var taskBoard = PCodeTaskBoardVisibility.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTargeted = false
    let onEditProjectSettings: (PCodeProjectGroup) -> Void

    private var sidebarBackground: Color {
        // Solid, a shade off the terminal's background: no vibrancy behind it.
        PCodeChromeStyle.frameBackground(for: NSColor(ghostty.config.backgroundColor))
    }

    /// Keep workspace destinations separate from controls that change the session list.
    private var browserSidebarActive: Bool {
        workspace.isGlobalBrowserFullWidth && !workspace.sessionSearchActive
    }

    private var sidebarHeader: some View {
        VStack(spacing: 8) {
            if browserSidebarActive {
                PCodeBrowserSidebarHeader(workspace: workspace)
            } else {
                PCodeSidebarNewConversationButton(project: workspace.selectedPane.map(workspace.projectName(for:))) {
                    workspace.newSession()
                }
            }
            PCodeWorkspaceDestinations(workspace: workspace, registry: workspace.browserRegistry,
                                       boardEnabled: taskBoard.enabled, compact: false)
            Divider()
            if !browserSidebarActive && !workspace.sessionSearchActive { sidebarHeaderRow }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var sidebarHeaderRow: some View {
        HStack(spacing: 4) {
            if workspace.unreadFilterOn {
                Button { workspace.unreadFilterOn = false } label: {
                    Label("Unread", systemImage: "xmark.circle.fill")
                        .labelStyle(.titleAndIcon)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help("Show all sessions")
                .accessibilityLabel("Clear unread filter")
            } else {
                Text("Sessions")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 4)
            sidebarIconButton("magnifyingglass", help: PCodeShortcutAction.findSession.help("Search sessions and open tabs")) {
                workspace.beginSessionSearch()
            }
            sidebarIconButton("folder.badge.plus", help: PCodeShortcutAction.openProject.help("Open or add project…")) {
                workspace.openDirectoryPicker()
            }
            PCodeSidebarSortControl(
                groupMode: workspace.sidebarGroupMode,
                sortMode: workspace.sidebarSortMode,
                unreadOnly: $workspace.unreadFilterOn,
                unreadCount: workspace.unreadCount,
                onSelectGroup: {
                    workspace.unreadFilterOn = false
                    workspace.setSidebarGroupMode($0)
                },
                onSelectSort: {
                    workspace.unreadFilterOn = false
                    workspace.setSidebarSortMode($0)
                }
            )
            .modifier(PCodeNudge(trigger: workspace.nothingUnreadSignal))
        }
    }

    private func sidebarIconButton(
        _ systemName: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.secondary)
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(PCodeChromeToggleStyle(active: false))
        .help(help)
        .accessibilityLabel(PCodeWorkspaceView.accessibilityLabel(fromHelp: help))
    }

    var body: some View {
        VStack(spacing: 0) {
            sidebarHeader
            if browserSidebarActive {
                PCodeBrowserSidebar(workspace: workspace, store: workspace.displayedBrowserStore)
            }
            if workspace.sessionSearchActive {
                PCodeSessionSearchPanel(workspace: workspace, search: workspace.sessionSearch)
            } else if !workspace.isGlobalBrowserFullWidth {
                sessionList
                if !workspace.archivedHistory.isEmpty {
                    PCodeArchivedSessionsFooter(count: workspace.archivedHistory.count) {
                        workspace.presentArchivedSessions()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(sidebarBackground)
        .onHover { workspace.sidebarHoverChanged($0) }
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color.accentColor.opacity(isDropTargeted ? 0.8 : 0), lineWidth: 2)
                .padding(2)
                .allowsHitTesting(false)
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFolderDrop(providers)
        }
        .onChange(of: isDropTargeted) { workspace.isSidebarDropTargeted = $0 }
        .onDisappear {
            isDropTargeted = false
            workspace.isSidebarDropTargeted = false
            folderDrag.end()
        }
    }

    private struct SidebarFolderLayoutSnapshot {
        let itemsByPath: [String: [PCodeSidebarFolderItem]]
        let orderKeysByPath: [String: [String]]
        let autoFitOrderSignature: [String: [String]]
        let activeGroups: [PCodeProjectGroup]
        let inactiveGroups: [PCodeProjectGroup]
        let collapsed: Set<String>
        let customHeightPaths: [String]
    }

    private func sidebarFolderLayoutSnapshot() -> SidebarFolderLayoutSnapshot {
        let groups = workspace.projectGroups
        let collapsed = workspace.collapsedFolders
        let customHeights = workspace.folderHeights
        var itemsByPath: [String: [PCodeSidebarFolderItem]] = [:]
        var orderKeysByPath: [String: [String]] = [:]
        var autoFitOrderSignature: [String: [String]] = [:]
        itemsByPath.reserveCapacity(groups.count)
        orderKeysByPath.reserveCapacity(groups.count)
        for group in groups where !collapsed.contains(group.path) {
            let items = workspace.folderDisplayItems(for: group)
            let keys = items.map(\.orderKey)
            itemsByPath[group.path] = items
            orderKeysByPath[group.path] = keys
            if customHeights[group.path] == nil {
                autoFitOrderSignature[group.path] = keys
            }
        }
        return SidebarFolderLayoutSnapshot(
            itemsByPath: itemsByPath,
            orderKeysByPath: orderKeysByPath,
            autoFitOrderSignature: autoFitOrderSignature,
            activeGroups: groups.filter(\.isActive),
            inactiveGroups: groups.filter { !$0.isActive },
            collapsed: collapsed,
            customHeightPaths: customHeights.keys.sorted()
        )
    }

    private var sessionList: some View {
        PCodeSidebarAgeClock { now in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 2) {
                    if workspace.unreadFilterOn {
                        unreadList(now: now)
                    } else if workspace.sidebarGroupMode == .status {
                        flatList(now: now)
                    } else if workspace.sidebarGroupMode == .none {
                        let rows = workspace.ungroupedSidebarRows
                        let selectedKey = workspace.selectedRowKey
                        let visible = PCodeSidebarPreview.rows(
                            rows, budget: workspace.sidebarHistoryLimit,
                            priority: { _ in false }, selected: { $0.row.key == selectedKey })
                        PCodeCrossFolderRowsView(
                            workspace: workspace,
                            peekTarget: workspace.peekTargetMirror,
                            pendingSelection: workspace.pendingSelection,
                            rows: visible,
                            now: now,
                            rowMenu: { rowMenu($0) }
                        )
                        if visible.count < rows.count || workspace.olderSidebarCount > 0 {
                            PCodeSidebarHistoryButton(title: "Show older sessions", action: workspace.showOlderSidebarSessions)
                        }
                    } else {
                        let layout = sidebarFolderLayoutSnapshot()
                        let activePaths = layout.activeGroups.map(\.path)
                        // Animate auto-fit expanded folders at the folder-list level so section-header
                        // changes glide the resize divider and lower folders in sync. Suppress the
                        // spring when folders collapse/expand or switch to/from custom heights.
                        VStack(alignment: .leading, spacing: 2) {
                            if !layout.activeGroups.isEmpty {
                                // No "Active" label: active folders lead the list, and the
                                // `Inactive · N` line below marks the boundary.
                                ForEach(layout.activeGroups) { group in
                                    folderSection(
                                        group,
                                        displayItems: layout.itemsByPath[group.path] ?? [],
                                        orderKeys: layout.orderKeysByPath[group.path] ?? [],
                                        sectionPaths: activePaths,
                                        now: now
                                    )
                                }
                            }
                            if !layout.inactiveGroups.isEmpty {
                                PCodeInactiveFolderList(
                                    groups: layout.inactiveGroups,
                                    collapsible: PCodeInactiveFolders.isCollapsible(
                                        activeCount: layout.activeGroups.count,
                                        inactiveCount: layout.inactiveGroups.count),
                                    expanded: workspace.inactiveFoldersExpanded,
                                    onToggle: { workspace.toggleInactiveFolders() }
                                ) { group, sectionPaths in
                                    folderSection(
                                        group,
                                        displayItems: layout.itemsByPath[group.path] ?? [],
                                        orderKeys: layout.orderKeysByPath[group.path] ?? [],
                                        sectionPaths: sectionPaths,
                                        now: now,
                                        inactiveStyle: true
                                    )
                                }
                            }
                        }
                        // Inner `.animation(nil, value:)` modifiers override the outer spring so
                        // collapsing/expanding folders or toggling custom heights stays instant.
                        .animation(nil, value: layout.collapsed)
                        .animation(nil, value: layout.customHeightPaths)
                        .animation(reduceMotion ? nil : PCodeSidebarMotion.reorder, value: layout.autoFitOrderSignature)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 4)
                .padding(.bottom, 12)
            }
        }
    }

    private func folderSection(
        _ group: PCodeProjectGroup,
        displayItems: [PCodeSidebarFolderItem],
        orderKeys: [String],
        sectionPaths: [String],
        now: Date,
        inactiveStyle: Bool = false
    ) -> some View {
        PCodeFolderSectionView(
            workspace: workspace,
            folderDrag: folderDrag,
            group: group,
            displayItems: displayItems,
            orderKeys: orderKeys,
            sectionPaths: sectionPaths,
            now: now,
            inactiveStyle: inactiveStyle,
            sidebarBackground: sidebarBackground,
            folderMenu: { folderMenu(group, sectionPaths: sectionPaths) },
            rowMenu: { rowMenu($0) }
        )
    }

    /// Status across all projects.
    @ViewBuilder
    private func flatList(now: Date) -> some View {
        let sections = workspace.flatSidebarSections()
        PCodeFlatSidebarSectionsView(
            workspace: workspace,
            peekTarget: workspace.peekTargetMirror,
            pendingSelection: workspace.pendingSelection,
            sections: sections,
            now: now,
            rowMenu: { rowMenu($0) }
        )
    }

    /// The unread filter: one flat list, each row naming its folder.
    @ViewBuilder
    private func unreadList(now: Date) -> some View {
        let rows = workspace.unreadFilterRows
        if rows.isEmpty {
            PCodeUnreadEmptyState { workspace.unreadFilterOn = false }
        } else {
            PCodeCrossFolderRowsView(
                workspace: workspace,
                peekTarget: workspace.peekTargetMirror,
                pendingSelection: workspace.pendingSelection,
                rows: rows,
                now: now,
                rowMenu: { rowMenu($0) }
            )
        }
    }

    private func handleFolderDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    url = direct
                } else {
                    url = nil
                }
                guard let url else { return }
                let path = url.standardizedFileURL.path
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                    return
                }
                DispatchQueue.main.async {
                    workspace.addFolder(path)
                }
            }
        }
        return accepted
    }

    @ViewBuilder private func folderMenu(_ group: PCodeProjectGroup, sectionPaths: [String]) -> some View {
        Button("New Session") { workspace.newSession(directory: group.path) }
        Button("Open in Conductor") { workspace.openConductor(forProject: group.path) }
        if taskBoard.enabled {
            Button("Add Task to Backlog…") { workspace.openQuickAddTask(for: group.path) }
            Button("Open Task Board") { workspace.openBoard(for: group.path) }
        }
        Button("New Schedule…") { workspace.presentNewSchedule(projectPath: group.path) }
        Button("Project Settings…") { onEditProjectSettings(group) }
        if let first = sectionPaths.first, first != group.path {
            Button("Move to Top of Section") {
                workspace.moveFolder(group.path, relativeTo: first, edge: .before, isActive: group.isActive)
            }
        }
        if workspace.folderHeights[group.path] != nil {
            Button("Reset Section Height") { workspace.resetFolderHeight(for: group.path) }
        }
        Divider()
        Button("Reveal in Finder") { PCodeWorkspace.reveal(group.path) }
        Button("Copy Path") { PCodeWorkspace.copy(group.path) }
        let hide = group.hideState
        if hide != .hidden {
            Divider()
            Button(hide.menuTitle) { workspace.removeFolder(group.path) }
                .disabled(hide != .available)
        }
    }

    /// The context and … menu of any session row.
    ///
    /// The right-click menu is built with the row body, which is skipped while the row's
    /// `PCodeSidebarRowProps` are equal: any workspace state read here to decide what the
    /// menu shows must also be in `PCodeSidebarRowProps.State`, or the menu goes stale.
    @ViewBuilder private func rowMenu(_ row: PCodeSidebarRow) -> some View {
        switch row {
        case .pane(let pane): openMenu(pane)
        case .dormant(let info): dormantMenu(info)
        case .hosted(let hosted): hostedMenu(hosted)
        case .recent(let info): recentMenu(info)
        }
    }

    @ViewBuilder private func readStateItem(_ row: PCodeSidebarRow) -> some View {
        let unread = workspace.isUnread(row)
        Button {
            workspace.setUnread(!unread, row: row)
        } label: {
            Label(unread ? "Mark as Read" : "Mark as Unread", systemImage: unread ? "circle" : "circle.fill")
        }
    }

    @ViewBuilder private func scheduleItem(_ row: PCodeSidebarRow) -> some View {
        Button {
            workspace.presentNewSchedule(forSession: row)
        } label: {
            Label("Schedule a Prompt…", systemImage: "clock")
        }
    }

    @ViewBuilder private func errorStateItem(_ row: PCodeSidebarRow) -> some View {
        let resolution = workspace.statusResolution(for: row)
        if resolution.hasUnderlyingFailure {
            let acknowledged = resolution.isFailureAcknowledged
            Button {
                workspace.setErrorAcknowledged(!acknowledged, row: row)
            } label: {
                Label(
                    acknowledged ? "Restore Error" : "Clear Error",
                    systemImage: acknowledged ? "exclamationmark.circle" : "checkmark.circle")
            }
        }
    }

    @ViewBuilder private func openMenu(_ pane: PCodeSessionPane) -> some View {
        if pane.id != workspace.selected {
            Button {
                workspace.peek.peekFromMenu(workspace.peekTarget(for: pane))
            } label: {
                Label("Peek", systemImage: "eye")
            }
            Divider()
        }
        readStateItem(.pane(pane))
        errorStateItem(.pane(pane))
        if let id = pane.sessionID {
            let pinned = workspace.isStarred(id)
            Button {
                workspace.toggleStar(id)
            } label: {
                Label(pinned ? "Unpin Session" : "Pin Session", systemImage: pinned ? "pin.slash" : "pin")
            }
            // Resolved on click: rows (and this menu) re-render only when their props
            // change, so a target built here could carry a stale title or directory.
            if !id.isEmpty {
                Button {
                    if let target = workspace.forkTarget(for: pane) { workspace.presentForkSheet(target) }
                } label: {
                    Label("Fork Session…", systemImage: "arrow.triangle.branch")
                }
            }
            scheduleItem(.pane(pane))
        }
        Divider()
        Button("Close Session") { workspace.requestClose(pane) }
        if pane.sessionID != nil {
            Button { workspace.archive(pane: pane) } label: {
                Label("Archive Session", systemImage: "archivebox")
            }
        }
        Divider()
        Button("Reveal Directory in Finder") { PCodeWorkspace.reveal(pane.directory) }
        if let id = pane.sessionID {
            Button("Copy Session ID") { PCodeWorkspace.copy(id) }
        }
    }

    @ViewBuilder private func dormantMenu(_ info: PCodeSessionInfo) -> some View {
        Button {
            workspace.peek.peekFromMenu(workspace.peekTarget(for: info))
        } label: {
            Label("Peek", systemImage: "eye")
        }
        Divider()
        readStateItem(.dormant(info))
        errorStateItem(.dormant(info))
        let pinned = workspace.isStarred(info.id)
        Button {
            workspace.toggleStar(info.id)
        } label: {
            Label(pinned ? "Unpin Session" : "Pin Session", systemImage: pinned ? "pin.slash" : "pin")
        }
        Button {
            workspace.presentForkSheet(workspace.forkTarget(for: info))
        } label: {
            Label("Fork Session…", systemImage: "arrow.triangle.branch")
        }
        scheduleItem(.dormant(info))
        Divider()
        Button("Close Session") { workspace.closeDormant(info.id) }
        Button { workspace.archive(info: info) } label: {
            Label("Archive Session", systemImage: "archivebox")
        }
        Divider()
        Button("Reveal Directory in Finder") { PCodeWorkspace.reveal(info.workspace) }
        Button("Copy Session ID") { PCodeWorkspace.copy(info.id) }
    }

    @ViewBuilder private func hostedMenu(_ hosted: PCodeHostedSession) -> some View {
        Button {
            workspace.peek.peekFromMenu(workspace.peekTarget(for: hosted))
        } label: {
            Label("Peek", systemImage: "eye")
        }
        Button("Attach") { workspace.open(hosted.info) }
        Divider()
        readStateItem(.hosted(hosted))
        errorStateItem(.hosted(hosted))
        let pinned = workspace.isStarred(hosted.id)
        Button {
            workspace.toggleStar(hosted.id)
        } label: {
            Label(pinned ? "Unpin Session" : "Pin Session", systemImage: pinned ? "pin.slash" : "pin")
        }
        Button {
            workspace.presentForkSheet(workspace.forkTarget(for: hosted.info))
        } label: {
            Label("Fork Session…", systemImage: "arrow.triangle.branch")
        }
        scheduleItem(.hosted(hosted))
        Divider()
        Button("Reveal Directory in Finder") { PCodeWorkspace.reveal(hosted.info.workspace) }
        Button("Copy Session ID") { PCodeWorkspace.copy(hosted.id) }
    }

    @ViewBuilder private func recentMenu(_ info: PCodeSessionInfo) -> some View {
        Button {
            workspace.peek.peekFromMenu(workspace.peekTarget(for: info))
        } label: {
            Label("Peek", systemImage: "eye")
        }
        Button("Open") { workspace.open(info) }
        Divider()
        readStateItem(.recent(info))
        errorStateItem(.recent(info))
        let pinned = workspace.isStarred(info.id)
        Button {
            workspace.toggleStar(info.id)
        } label: {
            Label(pinned ? "Unpin Session" : "Pin Session", systemImage: pinned ? "pin.slash" : "pin")
        }
        Button {
            workspace.presentForkSheet(workspace.forkTarget(for: info))
        } label: {
            Label("Fork Session…", systemImage: "arrow.triangle.branch")
        }
        scheduleItem(.recent(info))
        Button { workspace.archive(info: info) } label: {
            Label("Archive Session", systemImage: "archivebox")
        }
        Divider()
        Button("Reveal Directory in Finder") { PCodeWorkspace.reveal(info.workspace) }
        Button("Copy Session ID") { PCodeWorkspace.copy(info.id) }
    }
}

/// A brief sideways nudge each time `trigger` changes: "nothing to go to".
private struct PCodeNudge: ViewModifier {
    let trigger: Int
    @State private var offset: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .offset(x: offset)
            .onChange(of: trigger) { _ in
                guard !reduceMotion else { return }
                withAnimation(.easeOut(duration: PCodeMotion.scaled(0.07))) { offset = 4 }
                DispatchQueue.main.asyncAfter(deadline: .now() + PCodeMotion.scaled(0.07)) {
                    withAnimation(.spring(response: PCodeMotion.scaled(0.22), dampingFraction: 0.45)) { offset = 0 }
                }
            }
    }
}

/// Keep drafts and pins above the history budget. A selection made via search or
/// another view should never disappear behind Show More.
enum PCodeSidebarPreview {
    static let limit = 12

    static func rows<T>(_ rows: [T], budget: Int = limit, priority: (T) -> Bool, selected: (T) -> Bool) -> [T] {
        let prefix = rows.prefix(while: priority).count + budget
        guard rows.count > prefix else { return rows }
        return Array(rows.prefix(prefix)) + rows.dropFirst(prefix).filter(selected)
    }
}

private struct PCodeSidebarHistoryButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.leading, 24)
            .padding(.vertical, 5)
    }
}

/// Observes Peek and pending selection here rather than invalidating the whole sidebar.
private struct PCodeFlatSidebarSectionsView<RowMenu: View>: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var peekTarget: PCodePeekTargetMirror
    @ObservedObject var pendingSelection: PCodePendingSelection
    let sections: [(kind: PCodeSidebarFlatSectionKind, entries: [(row: PCodeSidebarRow, folder: String)])]
    let now: Date
    @ViewBuilder var rowMenu: (PCodeSidebarRow) -> RowMenu

    @Namespace private var sessionMoves
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("PCodeSidebarUnreadCollapsed") private var unreadCollapsed = false
    @AppStorage("PCodeSidebarRunningCollapsed") private var runningCollapsed = false
    @AppStorage("PCodeSidebarPinnedCollapsed") private var pinnedCollapsed = false
    @AppStorage("PCodeSidebarIdleCollapsed") private var idleCollapsed = false
    // Never restore a hidden request for input across launches or view switches.
    @State private var attentionCollapsed = false

    private func rowKeys(in kind: PCodeSidebarFlatSectionKind) -> Set<String> {
        Set(sections.first { $0.kind == kind }?.entries.map { $0.row.key } ?? [])
    }

    private func collapsed(_ kind: PCodeSidebarFlatSectionKind) -> Binding<Bool> {
        switch kind {
        case .needsYou: return $attentionCollapsed
        case .unread: return $unreadCollapsed
        case .running: return $runningCollapsed
        case .pinned: return $pinnedCollapsed
        case .idle: return $idleCollapsed
        }
    }

    private func header(_ kind: PCodeSidebarFlatSectionKind, count: Int) -> some View {
        let folded = collapsed(kind)
        return Button { folded.wrappedValue.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: folded.wrappedValue ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 10)
                Text(kind.title)
                Text(count, format: .number).monospacedDigit()
                    .foregroundStyle(kind == .needsYou ? Color.orange : Color.secondary)
                Spacer(minLength: 0)
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Color.secondary)
            .padding(.horizontal, 8)
            .frame(height: 21)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(kind.title), \(count) sessions")
        .accessibilityValue(folded.wrappedValue ? "Collapsed" : "Expanded")
    }

    var body: some View {
        let selected = workspace.selected
        let selectedKey = workspace.selectedRowKey
        let selectedKind = sections.first { $0.entries.contains { $0.row.key == selectedKey } }?.kind
        let requests = rowKeys(in: .needsYou)
        // Track membership, not recency or hover updates. Keep the two queues distinct
        // so pinning the only unread session still triggers a move.
        let movingQueues = [rowKeys(in: .pinned), rowKeys(in: .unread)]
        VStack(alignment: .leading, spacing: 10) {
            ForEach(sections, id: \.kind) { section in
                let folded = collapsed(section.kind).wrappedValue
                let count = section.entries.count + (section.kind == .idle ? workspace.olderSidebarCount : 0)
                let visible = section.kind == .idle && !folded ? PCodeSidebarPreview.rows(
                    section.entries, budget: workspace.sidebarHistoryLimit,
                    priority: { entry in
                        if case .pane(let pane) = entry.row, pane.isBlank { return true }
                        return false
                    },
                    selected: { $0.row.key == selectedKey }
                ) : section.entries
                VStack(alignment: .leading, spacing: 2) {
                    header(section.kind, count: count)
                    ForEach(folded ? [] : visible, id: \.row.id) { entry in
                        PCodeSidebarRowView(
                            workspace: workspace,
                            props: .make(
                                row: entry.row,
                                source: workspace,
                                isPeeked: { peekTarget.isPeeked(paneID: $0, sessionID: $1, selectedPaneID: selected) },
                                pendingRowKey: pendingSelection.rowKey,
                                now: now,
                                folderName: entry.folder,
                                flatSection: section.kind
                            ),
                            menu: rowMenu
                        )
                        .equatable()
                        .matchedGeometryEffect(id: entry.row.key, in: sessionMoves, properties: .position)
                        .transition(.identity)
                    }
                    if section.kind == .idle && !folded {
                        if visible.count < count {
                            PCodeSidebarHistoryButton(
                                title: "Show more (\(count - visible.count) remaining)",
                                action: workspace.showOlderSidebarSessions)
                        }
                        if workspace.sidebarHistoryLimit > PCodeSidebarPreview.limit {
                            PCodeSidebarHistoryButton(title: "Show fewer", action: workspace.resetSidebarHistory)
                        }
                    }
                }
            }
        }
        .padding(.top, 2)
        .animation(reduceMotion ? nil : PCodeSidebarMotion.reorder, value: movingQueues)
        .onChange(of: workspace.starredSessionIDs) { [previous = workspace.starredSessionIDs] current in
            let added = current.subtracting(previous)
            // This onChange captures the old sections, before the row moved.
            guard pinnedCollapsed, !added.isEmpty,
                  let pins = workspace.flatSidebarSections().first(where: { $0.kind == .pinned }) else { return }
            if pins.entries.contains(where: { $0.row.sessionID.map(added.contains) == true }) {
                pinnedCollapsed = false
            }
        }
        .onChange(of: requests) { [requests] current in
            if !current.isSubset(of: requests) { attentionCollapsed = false }
        }
        .onAppear {
            if let selectedKind, selectedKind.shouldRevealSelection() { collapsed(selectedKind).wrappedValue = false }
        }
        .onChange(of: selectedKind) { kind in
            if let kind, kind.shouldRevealSelection() { collapsed(kind).wrappedValue = false }
        }
        .onChange(of: selectedKey) { [selectedKey] _ in
            if let selectedKind, selectedKind.shouldRevealSelection(previousKey: selectedKey) {
                collapsed(selectedKind).wrappedValue = false
            }
        }
    }
}

/// A list of rows from every folder, each naming its folder: the unread filter and
/// Recent. Observes Peek itself so a Peek change re-resolves the rows here, not
/// the whole sidebar.
private struct PCodeCrossFolderRowsView<RowMenu: View>: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var peekTarget: PCodePeekTargetMirror
    @ObservedObject var pendingSelection: PCodePendingSelection
    let rows: [(row: PCodeSidebarRow, folder: String)]
    let now: Date
    @ViewBuilder var rowMenu: (PCodeSidebarRow) -> RowMenu

    var body: some View {
        let selected = workspace.selected
        VStack(alignment: .leading, spacing: 2) {
            ForEach(rows, id: \.row.id) { entry in
                PCodeSidebarRowView(
                    workspace: workspace,
                    props: .make(
                        row: entry.row,
                        source: workspace,
                        isPeeked: { peekTarget.isPeeked(paneID: $0, sessionID: $1, selectedPaneID: selected) },
                        pendingRowKey: pendingSelection.rowKey,
                        now: now,
                        folderName: entry.folder
                    ),
                    menu: rowMenu
                )
                .equatable()
            }
        }
    }
}

/// One session row of any kind: its title, subtitle, status and unread state, wired to
/// the workspace. Shared by the folder sections and the flat unread list.
///
/// It draws only `props`, which its list resolves, and compares them (`.equatable()`):
/// it doesn't observe the workspace or Peek, so a selection or Peek change redraws just
/// the rows it touches. `workspace` is held only for the actions.
private struct PCodeSidebarRowView<RowMenu: View>: View, Equatable {
    let workspace: PCodeWorkspace
    let props: PCodeSidebarRowProps
    var onToggleForkCollapse: (() -> Void)? = nil
    @ViewBuilder var menu: (PCodeSidebarRow) -> RowMenu

    /// Closures are left out: they act on `props.row` and the workspace, which don't change
    /// while the props are equal.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.props == rhs.props
    }

    private var row: PCodeSidebarRow { props.row }
    private var state: PCodeSidebarRowProps.State { props.state }

    var body: some View {
        // Concrete container + identity transitions keep the outer ForEach relocation transition
        // from firing when a session wakes in place from `.recent`/`.dormant`/`.hosted` -> `.pane`.
        ZStack {
            switch row {
            case .pane(let pane): paneRow(pane).transition(.identity)
            case .dormant(let info): sessionRow(
                onSelect: clicked,
                onTogglePin: { workspace.toggleStar(info.id) },
                onArchive: { workspace.archive(info: info) },
                peekTarget: { workspace.peekTarget(for: info) }
            ).transition(.identity)
            case .hosted(let hosted): sessionRow(
                onSelect: clicked,
                onTogglePin: { workspace.toggleStar(hosted.id) },
                onArchive: nil,
                peekTarget: { workspace.peekTarget(for: hosted) }
            ).transition(.identity)
            case .recent(let info): sessionRow(
                onSelect: clicked,
                onTogglePin: { workspace.toggleStar(info.id) },
                onArchive: { workspace.archive(info: info) },
                peekTarget: { workspace.peekTarget(for: info) }
            ).transition(.identity)
            }
        }
    }

    private func clicked() {
        if NSEvent.modifierFlags.contains(.command) {
            workspace.openAlongside(row)
        } else {
            workspace.choose(row)
        }
    }

    private func swipeActions(archive: (() -> Void)?) -> some ViewModifier {
        PCodeSwipeActions(toggle: { workspace.setUnread(!workspace.isUnread(row), row: row) }) {
            if state.sessionID != nil {
                Button {
                    PCodeRowSwipeRegion.dismiss()
                    if let id = row.sessionID { workspace.toggleStar(id) }
                } label: {
                    Image(systemName: state.isPinned ? "pin.slash" : "pin")
                }.help(state.isPinned ? "Unpin Session" : "Pin Session")
            }
            Menu { menu(row) } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).fixedSize().help("More Actions")
            if let archive {
                Button {
                    PCodeRowSwipeRegion.dismiss()
                    archive()
                } label: { Label("Archive", systemImage: "archivebox") }
            }
        }
    }

    @ViewBuilder
    private func paneRow(_ pane: PCodeSessionPane) -> some View {
        let sessionID = state.sessionID
        let (info, now): (PCodeSessionInfo?, Date) = {
            if case .pane(let info, let now) = state.content { return (info, now) }
            return (nil, Date())
        }()
        let archive: (() -> Void)? = sessionID.map { _ in { workspace.archive(pane: pane) } }
        PCodePaneRow(
            pane: pane,
            info: info,
            activity: state.resolution.activity,
            failureHelp: state.resolution.failureReason,
            attention: state.resolution.attention,
            traffic: state.traffic,
            now: now,
            activitySince: state.activitySince,
            folderName: state.folderName,
            isSelected: state.isSelected,
            isPeeked: state.isPeeked,
            isPinned: state.isPinned,
            scheduleTitle: state.scheduleTitle,
            forkEntry: props.forkEntry,
            flatSection: state.flatSection,
            onSelect: clicked,
            // Read the id on click: closures aren't compared by the row's `==`.
            onTogglePin: sessionID.map { _ in { if let id = pane.sessionID { workspace.toggleStar(id) } } },
            onToggleForkCollapse: onToggleForkCollapse,
            onOpenBrowser: { workspace.openBrowser(for: pane) },
            onMarkRead: { workspace.setUnread(false, row: .pane(pane)) },
            onArchive: archive,
            onHoverChange: { hovering in
                guard pane.id != workspace.selected, pane.id != workspace.alongsideID else { return }
                workspace.peek.rowHoverChanged(workspace.peekTarget(for: pane), hovering: hovering)
            }
        ) { menu(row) }
            .contextMenu { menu(row) }
            .modifier(swipeActions(archive: archive))
    }

    /// A dormant (open, no pcode running yet: started in a pane when selected), hosted or
    /// recent session.
    @ViewBuilder
    private func sessionRow(
        onSelect: @escaping () -> Void,
        onTogglePin: @escaping () -> Void,
        onArchive: (() -> Void)?,
        peekTarget: @escaping () -> PCodePeekTarget
    ) -> some View {
        let row = row
        let (title, subtitle, ageText): (String, String?, String?) = {
            if case .session(let title, let subtitle, let ageText) = state.content { return (title, subtitle, ageText) }
            return ("", nil, nil)
        }()
        PCodeSessionRow(
            title: title,
            subtitle: subtitle,
            folderName: state.folderName,
            ageText: ageText,
            activity: state.resolution.activity,
            failureHelp: state.resolution.failureReason,
            attention: state.resolution.attention,
            traffic: state.traffic,
            unread: state.unread,
            isSelected: state.isSelected,
            isPeeked: state.isPeeked,
            isPinned: state.isPinned,
            scheduleTitle: state.scheduleTitle,
            forkEntry: props.forkEntry,
            flatSection: state.flatSection,
            onSelect: onSelect,
            onTogglePin: onTogglePin,
            onToggleForkCollapse: onToggleForkCollapse,
            onMarkRead: { workspace.setUnread(false, row: row) },
            onArchive: onArchive,
            onHoverChange: { hovering in
                workspace.peek.rowHoverChanged(peekTarget(), hovering: hovering)
            }
        ) { menu(row) }
            .contextMenu { menu(row) }
            .modifier(swipeActions(archive: onArchive))
    }
}

/// One project folder section in the sidebar: auto-fits its sessions until the user drags its bottom divider.
private struct PCodeFolderSectionView<FolderMenu: View, RowMenu: View>: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var folderDrag: PCodeSidebarFolderDragState
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    let group: PCodeProjectGroup
    let displayItems: [PCodeSidebarFolderItem]
    let orderKeys: [String]
    let sectionPaths: [String]
    let now: Date
    /// In the Inactive list: a tighter header without the profile chip (its tag group
    /// names the profile once).
    var inactiveStyle = false
    let sidebarBackground: Color
    @ViewBuilder var folderMenu: () -> FolderMenu
    @ViewBuilder var rowMenu: (PCodeSidebarRow) -> RowMenu

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredHeight: CGFloat = 0
    @State private var dragStartHeight: CGFloat?
    @State private var dragLastProposedHeight: CGFloat?
    @State private var dragDidResize = false
    @State private var handleHovered = false
    /// Which edges of a custom-height section have rows scrolled past them.
    @State private var scrollFades = PCodeSidebarLayout.EdgeFades()
    /// The rows' last frame in the scroll view, kept out of view state so scrolling
    /// doesn't redraw the section; read again when the section is resized.
    @State private var scrollContent = PCodeScrollContentFrame()
    // Generic types can't hold static stored properties.
    private static var scrollSpace: String { "PCodeFolderScroll" }

    var body: some View {
        let collapsed = workspace.collapsedFolders.contains(group.path)
        let customHeight = workspace.folderHeights[group.path]
        let effectiveHeight = customHeight.map {
            PCodeSidebarLayout.effectiveFolderHeight(customHeight: $0, contentHeight: measuredHeight)
        }
        let visibleHeight = effectiveHeight ?? measuredHeight
        let isOverflowing: Bool = {
            guard let effectiveHeight, measuredHeight > 0 else { return false }
            return measuredHeight > effectiveHeight + 0.5
        }()
        let canResize = PCodeSidebarLayout.canResizeFolder(contentHeight: measuredHeight)

        VStack(alignment: .leading, spacing: 0) {
            PCodeFolderHeader(
                group: group,
                isCollapsed: collapsed,
                compact: inactiveStyle,
                unreadCount: group.unreadCount(workspace.unseenIDs),
                onToggle: { workspace.toggleCollapsed(group.path) },
                onOpenConductor: { workspace.openConductor(forProject: group.path) },
                onNewSession: { workspace.newSession(directory: group.path) },
                onNewSchedule: { workspace.presentNewSchedule(projectPath: group.path) },
                onSearch: { workspace.beginSessionSearch(projectPath: group.path) },
                onHide: group.hideState == .available ? { workspace.removeFolder(group.path) } : nil,
                folderMenu: folderMenu
            )
            .padding(.horizontal, 4)
            .opacity(folderDrag.dragging?.path == group.path ? 0.45 : 1)
            .onDrag {
                workspace.peek.clearHoverAndUnpinned()
                folderDrag.begin(path: group.path, isActive: group.isActive)
                return NSItemProvider(
                    item: Data(group.path.utf8) as NSData,
                    typeIdentifier: PCodeFolderOrdering.dragType.identifier
                )
            }
            .contextMenu { folderMenu() }

            let profileID = profileStore.profile(forProject: group.path).id
            PCodeCoordinationView(workspace: workspace, path: group.path, profileID: profileID, detail: false)
                .id("\(profileID):\(group.path)")

            if !collapsed {
                if let effectiveHeight {
                    ScrollView(.vertical) {
                        PCodeFolderRowsView(
                            workspace: workspace,
                            peekTarget: workspace.peekTargetMirror,
                            pendingSelection: workspace.pendingSelection,
                            group: group,
                            displayItems: displayItems,
                            orderKeys: orderKeys,
                            now: now,
                            rowMenu: rowMenu
                        )
                        .animation(
                            reduceMotion ? nil : PCodeSidebarMotion.reorder,
                            value: orderKeys
                        )
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                            updateMeasuredHeight(newHeight, customHeight: customHeight)
                        }
                        .background(GeometryReader { proxy in
                            Color.clear.preference(
                                key: PCodeFolderScrollFrameKey.self,
                                value: proxy.frame(in: .named(Self.scrollSpace)))
                        })
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(isOverflowing ? .automatic : .never)
                    .coordinateSpace(name: Self.scrollSpace)
                    .onPreferenceChange(PCodeFolderScrollFrameKey.self) { frame in
                        scrollContent.frame = frame
                        updateScrollFades(viewportHeight: effectiveHeight)
                    }
                    .onAppear { updateScrollFades(viewportHeight: effectiveHeight) }
                    .onChange(of: effectiveHeight) { updateScrollFades(viewportHeight: $0) }
                    .onChange(of: measuredHeight) { _ in updateScrollFades(viewportHeight: effectiveHeight) }
                    .frame(height: effectiveHeight)
                    // Rows cut by the section's edges fade out into the solid sidebar background
                    // via non-interactive gradient overlays (avoids offscreen `.mask` passes over
                    // spinning sidebar dots).
                    .overlay(
                        PCodeSidebarEdgeFade(color: sidebarBackground, top: scrollFades.top, bottom: scrollFades.bottom)
                            .allowsHitTesting(false)
                    )
                } else {
                    PCodeFolderRowsView(
                        workspace: workspace,
                        peekTarget: workspace.peekTargetMirror,
                        pendingSelection: workspace.pendingSelection,
                        group: group,
                        displayItems: displayItems,
                        orderKeys: orderKeys,
                        now: now,
                        rowMenu: rowMenu
                    )
                    .clipped()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                        updateMeasuredHeight(newHeight, customHeight: nil)
                    }
                }

                folderResizeDivider(
                    visibleHeight: visibleHeight,
                    contentHeight: measuredHeight,
                    canResize: canResize,
                    isCapped: isOverflowing,
                    hasStoredHeight: customHeight != nil
                )
            }
        }
        .onChange(of: collapsed) { isCollapsed in
            if isCollapsed {
                measuredHeight = 0
                scrollFades = .init()
                scrollContent.frame = .zero
                endFolderDragState()
                handleHovered = false
            }
        }
        .onChange(of: canResize) { resizable in
            if !resizable {
                endFolderDragState()
                handleHovered = false
            }
        }
        .onChange(of: customHeight == nil) { isAutoFit in
            if isAutoFit {
                scrollFades = .init()
                scrollContent.frame = .zero
            }
        }
        .overlay(alignment: .top) {
            if folderDrag.target == .init(path: group.path, edge: .before) {
                PCodeFolderDropIndicator()
                    .offset(y: -3)
            }
        }
        .overlay(alignment: .bottom) {
            if folderDrag.target == .init(path: group.path, edge: .after) {
                PCodeFolderDropIndicator()
                    .offset(y: 3)
            }
        }
        .zIndex(folderDrag.target?.path == group.path ? 1 : 0)
        .onDrop(
            of: [PCodeFolderOrdering.dragType],
            delegate: PCodeFolderDropDelegate(
                targetPath: group.path,
                targetIsActive: group.isActive,
                sectionPaths: sectionPaths,
                dragState: folderDrag,
                onMove: { moving, target, edge, isActive in
                    withAnimation(PCodeMotion.listReorder(reduceMotion: reduceMotion)) {
                        workspace.moveFolder(moving, relativeTo: target, edge: edge, isActive: isActive)
                    }
                }
            )
        )
    }

    private func updateMeasuredHeight(_ newHeight: CGFloat, customHeight: CGFloat?) {
        guard newHeight.isFinite, newHeight >= 0, abs(newHeight - measuredHeight) > 0.5 else { return }
        let hadMeasurement = measuredHeight > 0
        let oldEffective = customHeight.map {
            PCodeSidebarLayout.effectiveFolderHeight(customHeight: $0, contentHeight: measuredHeight)
        }
        let newEffective = customHeight.map {
            PCodeSidebarLayout.effectiveFolderHeight(customHeight: $0, contentHeight: newHeight)
        }
        // Smoothly glide when collapsing/expanding subsections auto-shrinks or re-grows a capped folder,
        // while keeping initial expand/mount and active drags instant.
        let shouldAnimate = hadMeasurement
            && !reduceMotion
            && dragStartHeight == nil
            && customHeight != nil
            && oldEffective != newEffective
        if shouldAnimate {
            withAnimation(PCodeSidebarMotion.reorder) {
                measuredHeight = newHeight
            }
        } else {
            measuredHeight = newHeight
        }
    }

    private func updateScrollFades(viewportHeight: CGFloat) {
        let fades = PCodeSidebarLayout.edgeFades(
            contentFrame: scrollContent.frame,
            contentHeight: measuredHeight,
            viewportHeight: viewportHeight
        )
        if fades != scrollFades { scrollFades = fades }
    }

    private func endFolderDragState() {
        guard dragStartHeight != nil || dragLastProposedHeight != nil || dragDidResize else { return }
        dragStartHeight = nil
        dragLastProposedHeight = nil
        dragDidResize = false
        workspace.isResizingSidebar = false
    }

    private func folderResizeDivider(
        visibleHeight: CGFloat,
        contentHeight: CGFloat,
        canResize: Bool,
        isCapped: Bool,
        hasStoredHeight: Bool
    ) -> some View {
        let active = canResize && (handleHovered || dragStartHeight != nil)
        let cursorDirection = PCodeSidebarLayout.folderResizeCursorDirection(
            visibleHeight: visibleHeight,
            contentHeight: contentHeight
        )
        return ZStack {
            // Space, not a rule, separates folders at rest; the line shows only on the
            // resize handle's hover or drag.
            Rectangle()
                .fill(active ? Color.accentColor.opacity(0.6) : Color.clear)
                .frame(height: active ? 2 : 1)
                .padding(.horizontal, 4)

            if canResize {
                PCodeResizeHandle(
                    orientation: .vertical,
                    verticalConstraint: cursorDirection,
                    onHover: { handleHovered = $0 },
                    onDoubleClick: { workspace.resetFolderHeight(for: group.path) },
                    onDragStart: {
                        dragStartHeight = visibleHeight
                        dragLastProposedHeight = nil
                        dragDidResize = isCapped
                        workspace.isResizingSidebar = true
                    },
                    onDragChanged: { delta in
                        let currentContent = measuredHeight
                        let start = dragStartHeight ?? visibleHeight
                        let proposed = start + delta
                        dragLastProposedHeight = proposed
                        switch PCodeSidebarLayout.resolvedFolderResize(
                            proposedHeight: proposed,
                            contentHeight: currentContent
                        ) {
                        case .custom(let clamped):
                            dragDidResize = true
                            workspace.setFolderHeight(clamped, maxHeight: currentContent, for: group.path)
                        case .autoFit:
                            // Keep the ScrollView mounted at full content height until release so dragging
                            // back up never remounts mid-drag, while still showing zero empty space.
                            // Ignore downward nudges when already at full height so a remembered cap isn't lost.
                            if dragDidResize, workspace.folderHeights[group.path] != nil {
                                workspace.setFolderHeight(currentContent, maxHeight: currentContent, for: group.path)
                            }
                        }
                    },
                    onDragEnded: {
                        if dragDidResize,
                           let proposed = dragLastProposedHeight,
                           PCodeSidebarLayout.resolvedFolderResize(
                               proposedHeight: proposed,
                               contentHeight: measuredHeight
                           ) == .autoFit {
                            workspace.resetFolderHeight(for: group.path)
                        }
                        endFolderDragState()
                    }
                )
                .transition(.identity)
            }
        }
        .frame(height: 9)
        .help(
            !canResize
                ? ""
                : (isCapped
                    ? "Drag to resize section · Double-click to auto-fit"
                    : (hasStoredHeight
                        ? "Drag up to shrink · Double-click to clear height limit"
                        : "Drag up to limit section height"))
        )
    }
}

/// Overlay gradients for a scrolled sidebar section: fades partly visible rows smoothly
/// into the solid `sidebarBackground` without forcing an offscreen `.mask` pass in WindowServer.
private struct PCodeSidebarEdgeFade: View {
    static let fadeHeight: CGFloat = 14
    var color: Color
    var top: Bool
    var bottom: Bool

    var body: some View {
        if top || bottom {
            VStack(spacing: 0) {
                if top {
                    LinearGradient(colors: [color, color.opacity(0)], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fadeHeight)
                }
                Spacer(minLength: 0)
                if bottom {
                    LinearGradient(colors: [color.opacity(0), color], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fadeHeight)
                }
            }
        }
    }
}

/// Refreshes relative sidebar ages every 30s only while the sidebar is visible,
/// avoiding a permanent `TimelineView` in the root SwiftUI graph.
private struct PCodeSidebarAgeClock<Content: View>: View {
    @Environment(\.pcodeWindowOnScreen) private var onScreen
    @State private var now = Date()
    @ViewBuilder var content: (Date) -> Content

    var body: some View {
        content(now)
            .task(id: onScreen) {
                guard onScreen else { return }
                now = Date()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30), tolerance: .seconds(5))
                    guard !Task.isCancelled else { break }
                    now = Date()
                }
            }
    }
}

/// A folder section's last scrolled content frame; a class so writing it redraws nothing.
private final class PCodeScrollContentFrame {
    var frame: CGRect = .zero
}

/// The scrolled folder content's frame in its ScrollView's coordinate space.
private struct PCodeFolderScrollFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

/// Mounted only while a project folder is expanded so `PCodeSidebarFolderTransitionState`
/// resets cleanly when the folder collapses or switches between auto-fit and custom-height scroll.
private struct PCodeFolderRowsView<RowMenu: View>: View {
    @ObservedObject var workspace: PCodeWorkspace
    /// Observed here, not by each row: a Peek change re-resolves this folder's row props
    /// and redraws only the rows whose `isPeeked` flipped.
    @ObservedObject var peekTarget: PCodePeekTargetMirror
    /// Likewise: a click's highlight redraws the row it lands on and the one it leaves.
    @ObservedObject var pendingSelection: PCodePendingSelection
    let group: PCodeProjectGroup
    let displayItems: [PCodeSidebarFolderItem]
    let orderKeys: [String]
    let now: Date
    @ViewBuilder var rowMenu: (PCodeSidebarRow) -> RowMenu

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var transitionState = PCodeSidebarFolderTransitionState()
    /// Shared with the Backlog rows so a started task's row glides into its session row.
    @Namespace private var taskLaunchNamespace

    var body: some View {
        let renderItems = transitionState.resolve(displayItems, reduceMotion: reduceMotion)
        let selected = workspace.selected
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(renderItems.enumerated()), id: \.element.id) { index, renderItem in
                let prevEndsFamily: Bool = {
                    guard index > 0 else { return false }
                    switch renderItems[index - 1].item {
                    case .row(let prevEntry, _): return prevEntry.endsFamily
                    case .quietForksToggle(let prevToggle, _): return prevToggle.endsFamily
                    }
                }()
                let topSpacing: CGFloat = {
                    guard index > 0 else { return 0 }
                    switch renderItem.item {
                    case .row(let entry, _) where entry.isNested:
                        return 0
                    case .quietForksToggle:
                        return 0
                    case .row:
                        return prevEndsFamily ? PCodeSidebarForkTree.familyBottomSpacing : 2
                    }
                }()
                switch renderItem.item {
                case .row(let entry, let section):
                    let toggleAction: (() -> Void)? = {
                        guard let sid = entry.row.sessionID else { return nil }
                        switch entry.collapseControl {
                        case .none:
                            return nil
                        case .manual:
                            return { workspace.toggleForkCollapsed(sid) }
                        case .activeQuiet:
                            return { workspace.toggleActiveForksExpanded(sid) }
                        }
                    }()
                    PCodeSidebarRowView(
                        workspace: workspace,
                        props: .make(
                            row: entry.row,
                            source: workspace,
                            isPeeked: { peekTarget.isPeeked(paneID: $0, sessionID: $1, selectedPaneID: selected) },
                            pendingRowKey: pendingSelection.rowKey,
                            now: now,
                            forkEntry: entry
                        ),
                        onToggleForkCollapse: toggleAction,
                        menu: rowMenu
                    )
                    .equatable()
                    .padding(.top, topSpacing)
                    .matchedGeometryEffect(
                        id: PCodeSidebarBacklogSection.launchGeometryID(
                            // A duplicated row (`#dup`) must not share the id with its twin.
                            taskID: renderItem.id.contains("#dup") ? nil : entry.row.launchGlideTaskID,
                            fallback: renderItem.id
                        ),
                        in: taskLaunchNamespace
                    )
                    .transition(
                        PCodeSidebarMotion.rowTransition(
                            section: section,
                            arrivalDirection: renderItem.arrivalDirection,
                            reduceMotion: reduceMotion
                        )
                    )
                case .quietForksToggle(let toggle, let section):
                    PCodeSidebarQuietForksRow(
                        toggle: toggle,
                        onExpand: { workspace.toggleActiveForksExpanded(toggle.parentSessionID) }
                    )
                    .transition(
                        PCodeSidebarMotion.rowTransition(
                            section: section,
                            arrivalDirection: renderItem.arrivalDirection,
                            reduceMotion: reduceMotion
                        )
                    )
                }
            }

            if group.remainingRecentCount > 0 {
                let remaining = group.remainingRecentCount
                let next = min(remaining, PCodeWorkspace.recentPageSize)
                Button {
                    workspace.showMoreRecent(group.path)
                } label: {
                    Text(next == remaining ? "Show \(remaining) more…" : "Show \(next) more of \(remaining)…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, PCodeSidebarLayout.rowTitleInset)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .padding(.top, renderItems.isEmpty ? 0 : 2)
            }

            if group.openRows.isEmpty && group.hostedSessions.isEmpty && group.recentSessions.isEmpty {
                Button {
                    workspace.newSession(directory: group.path)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.caption2)
                        Text("New session")
                            .font(.caption)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.leading, PCodeSidebarLayout.rowTitleInset)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }

            // Quiet footers under the folder's sessions, out of the status flow.
            PCodeSidebarScheduleSection(workspace: workspace, projectPath: group.path, now: now)
            PCodeSidebarBacklogSection(
                workspace: workspace,
                peekTarget: workspace.peekTargetMirror,
                projectPath: group.path,
                launchNamespace: taskLaunchNamespace
            )
        }
        // Stay leading-aligned once a dragged section switches into a ScrollView.
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
        .onChange(of: orderKeys) { _ in
            workspace.peek.clearHoverAndUnpinned()
        }
    }
}

/// A turn running: a soft accent center dot with a thin orbiting arc, distinct
/// in both color and motion from the settled idle and failed (`Color.red`) dots. Fills its frame; the center dot is 40% of it (~4.8pt in
/// a 12pt slot) so the orbiting arc reads cleanly.
struct PCodeRunningDot: View {
    @Environment(\.pcodeWindowOnScreen) private var onScreen

    var body: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            ZStack {
                // A Core Animation spin over a cached CGImage: the render server turns it
                // with zero offscreen masking, 30fps active, 10fps inactive, paused when hidden.
                PCodeRunningArc(onScreen: onScreen)
                Circle()
                    .fill(Color.accentColor.opacity(0.85))
                    .frame(width: side * 0.4, height: side * 0.4)
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .help("Running")
    }
}

/// The running dot's orbiting arc: a cached tapered-arc `CGImage` spun by a window-aware
/// `CABasicAnimation` so neither the main thread nor WindowServer mask passes run per frame.
private struct PCodeRunningArc: NSViewRepresentable {
    let onScreen: Bool

    func makeNSView(context: Context) -> ArcView {
        let view = ArcView()
        view.setEnvironmentOnScreen(onScreen)
        return view
    }

    func updateNSView(_ nsView: ArcView, context: Context) {
        nsView.setEnvironmentOnScreen(onScreen)
    }

    static func dismantleNSView(_ nsView: ArcView, coordinator: ()) {
        nsView.teardown()
    }

    final class ArcView: NSView {
        static let period: CFTimeInterval = 1.5
        static let lineWidth: CGFloat = 1.2
        static let sweep: CGFloat = 0.32
        private static let spinKey = "pcode.running.spin"
        private let spinner = CALayer()
        private var animationController: PCodeRepeatingAnimationController?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            // Clockwise from 3 o'clock with y pointing down, like SwiftUI's Circle().trim.
            spinner.isGeometryFlipped = true
            spinner.contentsGravity = .resizeAspect
            layer?.addSublayer(spinner)

            animationController = PCodeRepeatingAnimationController(
                layer: spinner,
                key: Self.spinKey,
                activeFrameRate: CAFrameRateRange(minimum: 10, maximum: 30, preferred: 30),
                inactiveFrameRate: CAFrameRateRange(minimum: 5, maximum: 10, preferred: 10),
                respectsReduceMotion: true,
                makeAnimation: { _ in
                    let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                    spin.fromValue = 0
                    spin.toValue = 2 * Double.pi
                    spin.duration = Self.period
                    spin.repeatCount = .infinity
                    spin.isRemovedOnCompletion = false
                    // Every dot shares one phase, as the clock-driven version did.
                    spin.beginTime = 0
                    spin.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: Self.period)
                    return spin
                }
            )
            animationController?.setRequested(true)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        deinit {
            NotificationCenter.default.removeObserver(self)
            let controller = animationController
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    controller?.detach()
                }
            }
        }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func setEnvironmentOnScreen(_ onScreen: Bool) {
            animationController?.setEnvironmentVisible(onScreen)
        }

        func teardown() {
            NotificationCenter.default.removeObserver(self)
            animationController?.detach()
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let side = min(bounds.width, bounds.height)
            let square = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
            spinner.bounds = CGRect(origin: .zero, size: square.size)
            spinner.position = CGPoint(x: square.midX, y: square.midY)
            CATransaction.commit()
            refreshArcImage()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            refreshArcImage()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(
                self, name: NSColor.systemColorsDidChangeNotification, object: nil)
            if window != nil {
                // The system accent can change under us; keep the arc matching the center dot.
                NotificationCenter.default.addObserver(
                    self, selector: #selector(systemColorsChanged),
                    name: NSColor.systemColorsDidChangeNotification, object: nil)
            }
            animationController?.attach(to: window)
            refreshArcImage()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            refreshArcImage()
        }

        @objc private func systemColorsChanged() { refreshArcImage() }

        private func refreshArcImage() {
            let side = min(bounds.width, bounds.height)
            guard side > 1 else { return }
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            var accentNS = NSColor.controlAccentColor
            effectiveAppearance.performAsCurrentDrawingAppearance {
                accentNS = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? NSColor.controlAccentColor
            }
            let head = PCodeTaperedArcImageCache.RGBA(accentNS)
            let tail = PCodeTaperedArcImageCache.RGBA(accentNS.withAlphaComponent(0))
            let mid = PCodeTaperedArcImageCache.RGBA(accentNS.withAlphaComponent(0.5))
            let img = PCodeTaperedArcImageCache.image(
                side: side,
                scale: scale,
                inset: 0,
                lineWidth: Self.lineWidth,
                startFrac: 0,
                endFrac: Self.sweep,
                startColor: tail,
                midColor: mid,
                endColor: head
            )
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            spinner.contentsScale = scale
            spinner.contents = img
            CATransaction.commit()
        }
    }
}

/// AppKit-backed resize handle with reliable cursor tracking (`resetCursorRects` + `cursorUpdate`)
/// and screen-space dragging so sibling `NSView`s (like Ghostty's terminal) never steal the cursor.
struct PCodeResizeHandle: NSViewRepresentable {
    enum Orientation {
        case horizontal
        case vertical
    }

    let orientation: Orientation
    var verticalConstraint: PCodeSidebarLayout.FolderResizeCursorDirection = .both
    var onHover: ((Bool) -> Void)?
    var onDoubleClick: (() -> Void)?
    var onDragStart: (() -> Void)?
    var onDragChanged: ((CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?

    func makeNSView(context: Context) -> HandleView {
        let view = HandleView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: HandleView, context: Context) {
        view.orientation = orientation
        view.verticalConstraint = verticalConstraint
        view.onHover = onHover
        view.onDoubleClick = onDoubleClick
        view.onDragStart = onDragStart
        view.onDragChanged = onDragChanged
        view.onDragEnded = onDragEnded
    }

    static func dismantleNSView(_ view: HandleView, coordinator: ()) {
        view.reset(deferCallbacks: true)
    }

    final class HandleView: NSView {
        var orientation: Orientation = .horizontal {
            didSet {
                if orientation != oldValue { window?.invalidateCursorRects(for: self) }
            }
        }
        var verticalConstraint: PCodeSidebarLayout.FolderResizeCursorDirection = .both {
            didSet {
                guard verticalConstraint != oldValue else { return }
                window?.invalidateCursorRects(for: self)
                if dragOrigin != nil {
                    cursor.set()
                } else if isHovered {
                    if let window, window.isKeyWindow,
                       bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
                        cursor.set()
                    } else {
                        isHovered = false
                        NSCursor.arrow.set()
                        let endHover = onHover
                        DispatchQueue.main.async { endHover?(false) }
                    }
                }
            }
        }
        var onHover: ((Bool) -> Void)?
        var onDoubleClick: (() -> Void)?
        var onDragStart: (() -> Void)?
        var onDragChanged: ((CGFloat) -> Void)?
        var onDragEnded: (() -> Void)?

        private var trackingArea: NSTrackingArea?
        private var dragOrigin: NSPoint?
        private var isHovered = false
        private var resignObserver: NSObjectProtocol?

        deinit {
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        }

        /// Ends any in-flight hover or drag. Called when the view leaves its window, is dismantled,
        /// or the window resigns key mid-drag (so `mouseUp` never arrives), so callers' drag guards
        /// and highlight state never get stuck. Pass `deferCallbacks: true` from SwiftUI teardown hooks
        /// (`dismantleNSView` / `viewWillMove(toWindow:)`) to avoid mutating `@State` mid-update.
        func reset(deferCallbacks: Bool = false) {
            let hadDrag = dragOrigin != nil
            let hadHover = isHovered
            dragOrigin = nil
            isHovered = false
            if hadHover {
                NSCursor.arrow.set()
            }
            let endDrag = hadDrag ? onDragEnded : nil
            let endHover = hadHover ? onHover : nil
            if deferCallbacks {
                if endDrag != nil || endHover != nil {
                    DispatchQueue.main.async {
                        endDrag?()
                        endHover?(false)
                    }
                }
            } else {
                endDrag?()
                endHover?(false)
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window {
                reset(deferCallbacks: true)
                if let resignObserver {
                    NotificationCenter.default.removeObserver(resignObserver)
                    self.resignObserver = nil
                }
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, resignObserver == nil else { return }
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.reset() }
            }
        }

        private func setHovered(_ hovered: Bool) {
            guard hovered != isHovered else { return }
            isHovered = hovered
            onHover?(hovered)
        }

        private var cursor: NSCursor {
            switch orientation {
            case .horizontal:
                return .resizeLeftRight
            case .vertical:
                switch verticalConstraint {
                case .both: return .resizeUpDown
                case .upOnly: return .resizeUp
                case .downOnly: return .resizeDown
                }
            }
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: cursor)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func cursorUpdate(with event: NSEvent) {
            cursor.set()
        }

        override func mouseEntered(with event: NSEvent) {
            cursor.set()
            setHovered(true)
        }

        override func mouseExited(with event: NSEvent) {
            if dragOrigin == nil {
                setHovered(false)
                NSCursor.arrow.set()
            }
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                onDoubleClick?()
                return
            }
            dragOrigin = NSEvent.mouseLocation
            cursor.set()
            onDragStart?()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let origin = dragOrigin else { return }
            let current = NSEvent.mouseLocation
            let delta: CGFloat = orientation == .horizontal
                ? current.x - origin.x
                : origin.y - current.y
            cursor.set()
            onDragChanged?(delta)
        }

        override func mouseUp(with event: NSEvent) {
            guard dragOrigin != nil else { return }
            dragOrigin = nil
            onDragEnded?()
            let local = convert(event.locationInWindow, from: nil)
            if !bounds.contains(local) {
                setHovered(false)
                NSCursor.arrow.set()
            }
        }
    }
}

/// The inactive folders under the active ones: a quiet `Inactive · N ›` line that
/// unfolds them, grouped by profile tag (untagged first, then each tag named once).
/// With no active folders there's no line; the folders show directly.
private struct PCodeInactiveFolderList<Folder: View>: View {
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    let groups: [PCodeProjectGroup]
    let collapsible: Bool
    let expanded: Bool
    let onToggle: () -> Void
    /// A folder section, given the paths it may be reordered among (its tag group).
    @ViewBuilder var folder: (PCodeProjectGroup, [String]) -> Folder

    var body: some View {
        let visible = Set(PCodeInactiveFolders.visiblePaths(
            groups.map(\.path), collapsible: collapsible, expanded: expanded))
        let byPath = Dictionary(groups.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let tagGroups = PCodeInactiveFolders.grouped(groups.map(\.path)) { profileStore.tag(forProject: $0) }

        VStack(alignment: .leading, spacing: 2) {
            if collapsible {
                PCodeInactiveFoldersLine(count: groups.count, expanded: expanded, onToggle: onToggle)
            }
            ForEach(tagGroups, id: \.tag) { tagGroup in
                let shown = tagGroup.paths.filter(visible.contains)
                if !shown.isEmpty {
                    if let tag = tagGroup.tag {
                        Text(tag)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.leading, 10)
                            .padding(.top, 5)
                            .accessibilityAddTraits(.isHeader)
                    }
                    ForEach(shown, id: \.self) { path in
                        if let group = byPath[path] {
                            folder(group, tagGroup.paths)
                        }
                    }
                }
            }
        }
    }
}

/// `Inactive · 14 ›`: folds and unfolds the inactive folders.
private struct PCodeInactiveFoldersLine: View {
    let count: Int
    let expanded: Bool
    let onToggle: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 4) {
                Text("Inactive")
                Text("·")
                Text("\(count)")
                    .monospacedDigit()
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                Spacer(minLength: 0)
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(hovering ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
            .lineLimit(1)
            .padding(.leading, 10)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 6)
        .onHover { hovering = $0 }
        .help(expanded ? "Hide inactive folders" : "Show inactive folders")
        .accessibilityLabel("Inactive folders, \(count)")
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

/// A project folder header in the sidebar: disclosure chevron, name, live status dots,
/// unread count, and hover search / Conductor / + / … buttons.
private struct PCodeFolderHeader<FolderMenu: View>: View {
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    let group: PCodeProjectGroup
    let isCollapsed: Bool
    /// Tighter rows and no profile chip (the Inactive list groups folders by profile).
    var compact = false
    let unreadCount: Int
    let onToggle: () -> Void
    let onOpenConductor: () -> Void
    let onNewSession: () -> Void
    let onNewSchedule: () -> Void
    let onSearch: () -> Void
    /// Nil when hiding would do nothing (the folder has live or starred sessions).
    let onHide: (() -> Void)?
    @ViewBuilder var folderMenu: () -> FolderMenu
    @State private var hovering = false
    /// Kept mounted until both the pointer leaves and any open … menu closes, so
    /// opening the menu never tears down its own SwiftUI `Menu` anchor.
    @State private var hoverControlsMounted = false
    @State private var hoverControlsWidth: CGFloat = 0
    @State private var trailingSlotWidth: CGFloat = 18
    /// The SF Symbol of the hover button under the pointer.
    @State private var hoveredButton: String?
    @Environment(\.colorScheme) private var colorScheme

    private var nonDefaultProfileName: String? {
        guard !compact else { return nil }
        return profileStore.tag(forProject: group.path)
    }

    private func hoverChanged(_ inside: Bool) {
        hovering = inside
        if inside {
            _ = PCodeMenuTracking.shared
            hoverControlsMounted = true
            return
        }
        hoveredButton = nil
        // An open … menu takes hover from the header; tear down only once it closes.
        PCodeMenuTracking.shared.whenNoMenuOpen { [$hovering, $hoverControlsMounted, $hoverControlsWidth] in
            if !$hovering.wrappedValue {
                $hoverControlsMounted.wrappedValue = false
                $hoverControlsWidth.wrappedValue = 0
            }
        }
    }

    private var effectiveHoverControlsWidth: CGFloat {
        // Before the first measurement: 18pt buttons with 2pt gaps (4, or 5 with Hide).
        hoverControlsWidth > 0 ? hoverControlsWidth : (onHide == nil ? 78 : 98)
    }

    @ViewBuilder private func hoverFadeGradient(contentWidth: CGFloat) -> some View {
        // The trailing status/unread slots sit outside the masked label; only fade the
        // portion of the hover overlay that actually reaches over `labelContent`.
        let overlapWidth = max(0, effectiveHoverControlsWidth - trailingSlotWidth - 5)
        if let stops = PCodeSidebarRowLayout.hoverFadeStops(
            contentWidth: contentWidth,
            overlayWidth: overlapWidth,
            fadeWidth: PCodeSidebarRowLayout.rootHoverFadeWidth
        ) {
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: stops.fadeStart),
                    .init(color: .clear, location: stops.fadeEnd),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        } else {
            Color.black
        }
    }

    @ViewBuilder private func collapsedCount(_ count: Int) -> some View {
        if isCollapsed, let label = PCodeUnread.badgeLabel(count) {
            Text(label)
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    var body: some View {
        let counts = group.activityCounts
        let summary = counts.description(unread: unreadCount, collapsed: isCollapsed)
        let labelContent = HStack(spacing: 7) {
            // A quiet folder at rest; on hover it turns into the disclosure chevron so the
            // header still says it collapses.
            Group {
                if hovering {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                } else {
                    Image(systemName: "folder")
                        .font(.system(size: 12))
                }
            }
            .foregroundStyle(.secondary)
            .frame(width: 15)
            Text(group.name)
                .font(.system(size: 13))
                .foregroundStyle(hovering ? Color.primary.opacity(0.85) : Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if let profileName = nonDefaultProfileName {
                Text(profileName)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
                    .help("Profile: \(profileName)")
            }
            Spacer(minLength: 4)
        }

        HStack(spacing: 5) {
            // Use `onTapGesture` rather than a plain `Button` so dragging anywhere on the
            // folder header immediately begins `.onDrag` instead of being swallowed by a
            // button press-tracking gesture. Keep the tap/accessibility wrapper and the
            // trailing `PCodeRunningDot` outside the hover `.mask` branch so hovering never
            // recreates `NSViewRepresentable` or masks a 30fps `CABasicAnimation`.
            Group {
                if hovering {
                    labelContent.mask {
                        GeometryReader { proxy in
                            hoverFadeGradient(contentWidth: proxy.size.width)
                        }
                    }
                } else {
                    labelContent
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onToggle)
            .help("\(group.abbreviatedPath)\n\(summary)\nDrag to reorder within this section")
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(group.name)
            .accessibilityValue(summary)
            .accessibilityAction { onToggle() }
            .accessibilityAction(named: Text("Search sessions in \(group.name)"), onSearch)
            .accessibilityAction(named: Text("Open Conductor for \(group.name)"), onOpenConductor)
            .accessibilityAction(named: Text("New session in \(group.name)"), onNewSession)
            .accessibilityAction(named: Text("New schedule in \(group.name)"), onNewSchedule)
            .accessibilityActions {
                if let onHide { Button("Hide \(group.name)", action: onHide) }
            }

            HStack(spacing: 5) {
                if counts.waiting > 0 {
                    HStack(spacing: 3) {
                        Circle().fill(Color.orange).frame(width: 6, height: 6)
                        collapsedCount(counts.waiting)
                    }
                    .help("\(counts.waiting) waiting for your input")
                }
                if counts.failed > 0 {
                    HStack(spacing: 3) {
                        Circle().fill(Color.red).frame(width: 6, height: 6)
                        collapsedCount(counts.failed)
                    }
                    .help("\(counts.failed) failed or incomplete")
                }
                if counts.running > 0 {
                    HStack(spacing: 2) {
                        PCodeRunningDot().frame(width: 12, height: 12)
                        collapsedCount(counts.running)
                    }
                    .help("\(counts.running) running")
                }

                // Unread pill stays in flow so the folder name keeps full width when unhovered.
                PCodeUnreadCountPill(count: unreadCount)
                    .help(PCodeUnread.countDescription(unreadCount))
                    .frame(minWidth: 18, alignment: .trailing)
            }
            .accessibilityHidden(true) // The disclosure announces all counts, even while hovered.
            .opacity(hovering ? 0 : 1)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                if abs(width - trailingSlotWidth) > 0.5 {
                    trailingSlotWidth = width
                }
            }
        }
        // Mount hover controls only while hovered (and while their … menu is open) so each
        // folder doesn't add focusable AppKit button/menu views at rest. Because they live
        // in a trailing overlay, hovering never shifts the header layout; VoiceOver still
        // sees the key actions via `.accessibilityAction(named:)` above.
        .overlay(alignment: .trailing) {
            if hoverControlsMounted {
                HStack(spacing: 2) {
                    hoverButton("magnifyingglass", size: 10.5, help: "Search sessions in \(group.name)", action: onSearch)
                    hoverButton(
                        PCodeConductor.systemImage, size: 10.5,
                        help: "Open Conductor for \(group.name)", action: onOpenConductor)
                    hoverButton("plus", size: 11, help: "New session in \(group.name)", action: onNewSession)
                    if let onHide {
                        hoverButton(
                            "eye.slash", size: 10,
                            help: "Hide \(group.name) until you open a session in it", action: onHide)
                    }
                    hoverMenuButton
                }
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: PCodeHoverOverlayWidthKey.self, value: proxy.size.width)
                    }
                )
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
            }
        }
        .onPreferenceChange(PCodeHoverOverlayWidthKey.self) { width in
            if abs(width - hoverControlsWidth) > 0.5 {
                hoverControlsWidth = width
            }
        }
        .textCase(nil)
        .padding(.vertical, compact ? 2.5 : 5)
        // The header sits 4pt in from the section edge; widen the hover pill (and the area
        // that responds to the pointer) by that much so it lines up with the row pills.
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hovering ? PCodeSidebarStyle.hoverFill(colorScheme: colorScheme) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover(perform: hoverChanged)
        .padding(.horizontal, -4)
    }

    private var hoverMenuButton: some View {
        let hovered = hoveredButton == "ellipsis"
        return Menu {
            folderMenu()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(hovered ? Color.primary.opacity(0.95) : Color.secondary)
                .frame(width: 18, height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(hovered ? 0.12 : 0))
                )
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { inside in
            if inside { hoveredButton = "ellipsis" } else if hoveredButton == "ellipsis" { hoveredButton = nil }
        }
        .help("More actions for \(group.name)")
        .accessibilityLabel("More actions for \(group.name)")
    }

    private func hoverButton(
        _ symbol: String, size: CGFloat, help: String, action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredButton == symbol
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(hovered ? Color.primary.opacity(0.95) : Color.secondary)
                .frame(width: 18, height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(hovered ? 0.12 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hoveredButton = symbol } else if hoveredButton == symbol { hoveredButton = nil }
        }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Optional per-project settings sheet (currently unified Profile override).
private struct PCodeProjectSettingsSheet: View {
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    let projectName: String
    let projectPath: String
    let onDismiss: () -> Void

    private var inherited: PCodeResolvedProfile {
        profileStore.inheritedProfile(forProject: projectPath)
    }

    private var inheritLabel: String {
        switch inherited.source {
        case .directory(let dir):
            return "Inherit (\(inherited.profile.name) — \(dir))"
        case .default, .override:
            return "Inherit (\(inherited.profile.name))"
        }
    }

    private var selectionBinding: Binding<UUID?> {
        Binding(
            get: { profileStore.overrideID(forProject: projectPath) },
            set: { profileStore.setProjectOverride($0, forProject: projectPath) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(projectName)
                    .font(.headline)
                Text(PCodeProfilesConfig.abbreviatedPath(projectPath))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("Profile")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 60, alignment: .trailing)

                    Picker("", selection: selectionBinding) {
                        Text(inheritLabel).tag(UUID?.none)
                        Divider()
                        ForEach(profileStore.profiles) { profile in
                            Text(profile.name).tag(Optional(profile.id))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Text("Sets the AI logins (/login, model turns, /usage) and default browser profile for new sessions and tabs in this project. Running sessions adopt changes on restart.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 70)
            }

            Divider()

            HStack {
                Button("Manage Profiles…") {
                    onDismiss()
                    PCodeSettingsController.shared.show(tab: "profiles")
                }
                .controlSize(.small)
                Spacer()
                Button("Done") {
                    onDismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            profileStore.reload()
        }
    }
}

extension PCodeWorkspace {
    func observedSince(_ activity: PCodeSessionPane.Activity, for pane: PCodeSessionPane) -> Date? {
        let key = PCodeSidebarRow.pane(pane).key
        switch activity {
        case .running: return activityTracker.runningSince[key]
        case .waiting: return activityTracker.waitingSince[key]
        case .idle, .failed: return nil
        }
    }
}

private struct PCodePaneRow<Actions: View>: View {
    @ObservedObject var pane: PCodeSessionPane
    var info: PCodeSessionInfo?
    var activity: PCodeSessionPane.Activity
    var failureHelp: String? = nil
    var attention: PCodeSessionAttention? = nil
    var traffic: PCodeSessionTraffic.Cue? = nil
    var now: Date = Date()
    var activitySince: Date? = nil
    var folderName: String? = nil
    var isSelected = false
    var isPeeked = false
    var isPinned = false
    var scheduleTitle: String? = nil
    var forkEntry: PCodeSidebarForkTree.Entry? = nil
    var flatSection: PCodeSidebarFlatSectionKind? = nil
    var onSelect: () -> Void
    var onTogglePin: (() -> Void)? = nil
    var onToggleForkCollapse: (() -> Void)? = nil
    var onOpenBrowser: (() -> Void)? = nil
    var onMarkRead: (() -> Void)? = nil
    var onArchive: (() -> Void)? = nil
    var onHoverChange: ((Bool) -> Void)? = nil
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        if pane.isBlank, let composer = pane.composer {
            PCodeDraftPaneRow(
                draft: composer.draftTitle,
                folderName: folderName,
                flatSection: flatSection,
                isSelected: isSelected,
                isPeeked: isPeeked,
                onSelect: onSelect,
                onHoverChange: onHoverChange,
                actions: actions)
        } else {
            let title = PCodeWorkspace.displayTitle(paneTitle: pane.title, savedLabel: pane.savedLabel(saved: info))
            let responseDate = pane.lastResponseDate(saved: info)
            let age = flatSection != nil || folderName != nil
                ? PCodeSidebarRowProps.timing(activity: activity, since: activitySince, updated: responseDate, now: now)
                : PCodeWorkspace.relativeTime(responseDate, now: now)
            PCodeSessionRow(
                title: title,
                subtitle: PCodeSidebarRowProps.subtitle(project: folderName, age: age),
                folderName: folderName,
                ageText: age,
                activity: activity,
                failureHelp: failureHelp,
                attention: attention,
                traffic: traffic,
                unread: pane.unseen,
                isSelected: isSelected,
                isPeeked: isPeeked,
                isPinned: isPinned,
                scheduleTitle: scheduleTitle,
                forkEntry: forkEntry,
                flatSection: flatSection,
                browserPane: pane,
                onSelect: onSelect,
                onTogglePin: onTogglePin,
                onToggleForkCollapse: onToggleForkCollapse,
                onOpenBrowser: onOpenBrowser,
                onMarkRead: onMarkRead,
                onArchive: onArchive,
                onHoverChange: onHoverChange,
                actions: actions)
        }
    }
}

/// A blank pane's row (`PCodeBlankPane`): a draft, not a session. It is titled with the
/// draft's first line and has no pin or age.
private struct PCodeDraftPaneRow<Actions: View>: View {
    @ObservedObject var draft: PCodeComposerDraftTitle
    var folderName: String? = nil
    var flatSection: PCodeSidebarFlatSectionKind? = nil
    var isSelected: Bool
    var isPeeked = false
    var onSelect: () -> Void
    var onHoverChange: ((Bool) -> Void)?
    var actions: () -> Actions

    var body: some View {
        PCodeSessionRow(
            title: PCodeBlankPane.rowTitle(draftTitle: draft.title),
            subtitle: nil,
            folderName: folderName,
            activity: .idle,
            isSelected: isSelected,
            isPeeked: isPeeked,
            isDraft: true,
            flatSection: flatSection,
            onSelect: onSelect,
            onHoverChange: onHoverChange,
            actions: actions)
    }
}

private struct PCodeHoverOverlayWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Status and Recent stack project and timing below the title. Folder rows stay single-line.
///
/// The leading slot is the row's one status mark: the running spinner, the waiting or
/// failed dot, a `notify_user` kind's glyph, or the accent unread dot (`PCodeSidebarRowLayout.showsUnreadDot`). An
/// unread row's title is full contrast; a read row is slightly dimmed. At rest the title
/// reaches as far right as possible next to compact trailing metadata (pin indicator and
/// age). On hover, action buttons overlay the trailing edge while the title smoothly fades
/// underneath them without reflowing.
private struct PCodeSessionRow<Actions: View>: View {
    var title: String
    var subtitle: String?
    /// Project under the title in Status and Recent (nil inside folder sections).
    var folderName: String? = nil
    /// Short relative age shown at the trailing edge at rest (e.g. "4m", "1d").
    var ageText: String? = nil
    /// Resolved conversation status (idle draws nothing).
    var activity: PCodeSessionPane.Activity?
    /// Optional tooltip override when `activity == .failed`.
    var failureHelp: String? = nil
    /// The `notify_user` flag a waiting row is waiting on: its kind picks the mark.
    var attention: PCodeSessionAttention? = nil
    var traffic: PCodeSessionTraffic.Cue? = nil
    /// A finished response not yet read here.
    var unread = false
    var isSelected = false
    /// Peek is previewing this row: an accent outline (`PCodePeekStyle.outline`),
    /// distinct from the selected row's accent fill.
    var isPeeked = false
    var isPinned = false
    /// The schedule this session is a run of: a small clock at rest.
    var scheduleTitle: String? = nil
    /// A blank pane's draft row: a compose glyph for the dot, and secondary text.
    var isDraft = false
    var forkEntry: PCodeSidebarForkTree.Entry? = nil
    /// A Status section, including Needs You. Recent has no section.
    var flatSection: PCodeSidebarFlatSectionKind? = nil
    var browserPane: PCodeSessionPane? = nil
    var onSelect: () -> Void
    var onTogglePin: (() -> Void)? = nil
    var onToggleForkCollapse: (() -> Void)? = nil
    var onOpenBrowser: (() -> Void)? = nil
    /// Shown on hover beside Pin/Archive while unread: one click marks the session read.
    var onMarkRead: (() -> Void)? = nil
    /// Shown on hover beside the … button: one click archives the session.
    var onArchive: (() -> Void)? = nil
    var onHoverChange: ((Bool) -> Void)? = nil
    @ViewBuilder var actions: () -> Actions
    @State private var hovering = false
    @State private var markReadHovered = false
    @State private var pinHovered = false
    @State private var archiveHovered = false
    @State private var hoverControlsWidth: CGFloat = 0
    /// The hover controls are mounted only from hover until the pointer leaves (and any
    /// menu they opened closes). Kept mounted at rest, every row's hidden … `Menu`
    /// (an AppKit popup button) and buttons made each SwiftUI layout pass of the
    /// window, and its accessibility focus walk, scale with the sidebar's length.
    @State private var hoverControlsMounted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private func hoverChanged(_ inside: Bool) {
        hovering = inside
        if inside {
            // Ensure menu tracking is observing before the user can click this row's … Menu.
            _ = PCodeMenuTracking.shared
            hoverControlsMounted = true
            return
        }
        markReadHovered = false
        pinHovered = false
        archiveHovered = false
        // An open … menu takes the hover from the row; tear down only once it closes.
        PCodeMenuTracking.shared.whenNoMenuOpen { [$hovering, $hoverControlsMounted, $hoverControlsWidth] in
            if !$hovering.wrappedValue {
                $hoverControlsMounted.wrappedValue = false
                $hoverControlsWidth.wrappedValue = 0
            }
        }
    }

    /// The measured width once the controls have been laid out, else an estimate, so the
    /// title's fade under them is right on the first hovered frame.
    private func effectiveHoverControlsWidth(compact: Bool) -> CGFloat {
        if hoverControlsWidth > 0 { return hoverControlsWidth }
        return PCodeSidebarRowLayout.estimatedHoverControlsWidth(
            compact: compact,
            showsMarkRead: PCodeSidebarRowLayout.showsMarkReadButton(unread: unread, hasAction: onMarkRead != nil),
            showsPin: onTogglePin != nil,
            showsArchive: onArchive != nil
        )
    }

    private var forkHelpText: String {
        if let parent = forkEntry?.parentTitle, !parent.isEmpty {
            return "Forked from \(parent)"
        }
        return "Forked session"
    }

    /// What VoiceOver says of the row's state, e.g. "Unread, running".
    static func stateDescription(
        unread: Bool, activity: PCodeSessionPane.Activity?, attention: PCodeSessionAttention? = nil
    ) -> String {
        var parts: [String] = []
        if unread { parts.append("Unread") }
        switch activity {
        case .running?: parts.append("Running")
        case .waiting?: parts.append(attention?.label ?? "Waiting for input")
        case .failed?: parts.append("Failed")
        case .idle?, nil: break
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        let subtitleText = subtitle ?? ""
        let isFlat = flatSection != nil || folderName != nil
        let isNested = !isFlat && forkEntry?.isNested == true
        let pillLeadingX = isFlat ? 0 : PCodeSidebarForkTree.pillLeadingX(forDepth: forkEntry?.depth ?? 0)
        let showsUnreadDot = PCodeSidebarRowLayout.showsUnreadDot(activity: activity, unread: unread)
        let isActive = activity != nil && activity != .idle
        let hasNestedStatus = isNested && (isDraft || showsUnreadDot || isActive)
        let hasOrphanForkBadge = !isFlat && !isNested && forkEntry?.isFork == true
        let showsPeekOutline = isPeeked && !isSelected
        let titleColor: Color = {
            if isDraft { return Color.secondary }
            if unread || isSelected || showsPeekOutline { return Color.primary.opacity(0.94) }
            if isFlat { return Color.primary.opacity(isActive ? 0.92 : 0.72) }
            if isNested {
                return Color.primary.opacity(isActive ? 0.84 : 0.65)
            }
            return Color.primary.opacity(0.76)
        }()
        let titleFont: Font = isNested
            ? .system(size: 11.5)
            : .system(size: 12.5, weight: (unread || isSelected) ? .medium : .regular)
        HStack(spacing: isNested ? (hasNestedStatus ? 3.5 : 0) : PCodeSidebarLayout.rowStatusGap) {
            // Sticky rows can outlive their section's status. Always use the live resolution.
            if !isNested || hasNestedStatus {
                statusMark(showsUnreadDot: showsUnreadDot, compact: isNested)
            }
            ZStack(alignment: .trailing) {
                let titleRow = HStack(spacing: isNested ? 3.5 : 6) {
                    // Keep the status slot and trailing attention controls independent.
                    if let traffic {
                        Image(systemName: traffic.outgoing ? "arrow.up.right.circle.fill" : "arrow.down.left.circle.fill")
                            .font(.system(size: isNested ? 11 : 13, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .help(traffic.help)
                            .accessibilityLabel(traffic.help)
                    }
                    if hasOrphanForkBadge {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.secondary.opacity(0.75))
                            .help(forkHelpText)
                    }
                    Group {
                        if isFlat {
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text(title)
                                    .font(titleFont)
                                    .foregroundStyle(titleColor)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                HStack(spacing: 5) {
                                    Text(folderName ?? "")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Color.secondary.opacity(isSelected ? 1 : 0.85))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if !hovering {
                                        restingTrailingControls(compact: false)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .frame(minHeight: 15)
                            }
                        } else {
                            Text(title)
                                .font(titleFont)
                                .foregroundStyle(titleColor)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(subtitleText.isEmpty ? title : "\(title), \(subtitleText)")
                    .accessibilityValue(
                        Self.stateDescription(unread: unread, activity: activity, attention: attention))
                    .accessibilityActions {
                        if let entry = forkEntry, let onToggleForkCollapse {
                            switch entry.collapseControl {
                            case .none:
                                EmptyView()
                            case .manual(let count, let isCollapsed):
                                Button(
                                    isCollapsed
                                        ? "Show \(count) forked session\(count == 1 ? "" : "s")"
                                        : "Collapse forked sessions",
                                    action: onToggleForkCollapse
                                )
                            case .activeQuiet(let count, let isExpanded):
                                Button(
                                    isExpanded
                                        ? "Hide idle forks"
                                        : "Show \(count) idle fork\(count == 1 ? "" : "s")",
                                    action: onToggleForkCollapse
                                )
                            }
                        }
                        if let browserPane, let onOpenBrowser,
                           browserPane.browserStore.hasAnyTabAgentDriving
                            || browserPane.browserStore.hasAnyTabPaused
                            || browserPane.composer?.state.browserPaneEnabled == true
                            || (browserPane.inspectorState.isOpen && browserPane.inspectorState.activeTab == .browser)
                        {
                            Button("Open Browser", action: onOpenBrowser)
                        }
                        if PCodeSidebarRowLayout.showsMarkReadButton(unread: unread, hasAction: onMarkRead != nil),
                           let onMarkRead
                        {
                            Button("Mark as Read", action: onMarkRead)
                        }
                        if let onTogglePin {
                            Button(isPinned ? "Unpin" : "Pin", action: onTogglePin)
                        }
                        if let onArchive {
                            Button("Archive", action: onArchive)
                        }
                    }
                    if !isFlat, !hovering {
                        restingTrailingControls(compact: isNested)
                            .accessibilityHidden(true)
                    }
                }
                if hovering {
                    titleRow.mask {
                        GeometryReader { proxy in
                            hoverFadeGradient(contentWidth: proxy.size.width, compact: isNested)
                        }
                    }
                } else {
                    titleRow
                }

                if hoverControlsMounted {
                    hoverTrailingControls(compact: isNested)
                        .background(
                            GeometryReader { proxy in
                                Color.clear.preference(key: PCodeHoverOverlayWidthKey.self, value: proxy.size.width)
                            }
                        )
                        .opacity(hovering ? 1 : 0)
                        .allowsHitTesting(hovering)
                }
            }
            .onPreferenceChange(PCodeHoverOverlayWidthKey.self) { width in
                if abs(width - hoverControlsWidth) > 0.5 {
                    hoverControlsWidth = width
                }
            }
            // Same height for every single-line row, whichever controls it shows.
            .frame(minHeight: isNested ? 15 : 18)
        }
        .padding(.leading, isFlat ? 8 : (isNested ? PCodeSidebarForkTree.nestedPillLeadingPadding : PCodeSidebarLayout.rowPadding))
        .padding(.trailing, isFlat ? 8 : PCodeSidebarLayout.rowPadding)
        .padding(.vertical, isNested ? 2.5 : (isFlat ? 5.5 : 5))
        .background {
            let pill = RoundedRectangle(cornerRadius: isNested ? 5 : 7, style: .continuous)
            ZStack {
                pill
                    .fill(
                        isSelected
                            ? PCodeSidebarStyle.selectionFill(colorScheme: colorScheme)
                            : (hovering || showsPeekOutline ? PCodeSidebarStyle.hoverFill(colorScheme: colorScheme) : Color.clear)
                    )
                    .animation(nil, value: isSelected)
                    .animation(nil, value: hovering)
                    .animation(nil, value: showsPeekOutline)
                pill
                    .strokeBorder(PCodePeekStyle.outline, lineWidth: 1.5)
                    .opacity(showsPeekOutline ? 1 : 0)
                    .animation(
                        isSelected ? nil : PCodeMotion.micro(reduceMotion: reduceMotion),
                        value: showsPeekOutline
                    )
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onSelect() }
        .onHover { inside in
            hoverChanged(inside)
            onHoverChange?(inside)
        }
        .onChange(of: unread) { isUnread in
            if !isUnread { markReadHovered = false }
        }
        .padding(.leading, pillLeadingX)
        .padding(.top, isNested ? PCodeSidebarForkTree.nestedRowTopGap : 0)
        .overlay(alignment: .leading) {
            if let entry = forkEntry, entry.isNested {
                PCodeSidebarForkRail(
                    depth: entry.depth,
                    isFirstSibling: entry.isFirstSibling,
                    isLastSibling: entry.isLastSibling,
                    ancestorHasMoreSiblings: entry.ancestorHasMoreSiblings,
                    topInset: PCodeSidebarForkTree.nestedRowTopGap,
                    isSelected: isSelected,
                    isHovered: hovering || showsPeekOutline
                )
            }
        }
        .animation(PCodeMotion.micro(reduceMotion: reduceMotion), value: unread)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    @ViewBuilder private func hoverFadeGradient(contentWidth: CGFloat, compact: Bool) -> some View {
        let fadeWidth = compact
            ? PCodeSidebarRowLayout.nestedHoverFadeWidth
            : PCodeSidebarRowLayout.rootHoverFadeWidth
        if let stops = PCodeSidebarRowLayout.hoverFadeStops(
            contentWidth: contentWidth,
            overlayWidth: effectiveHoverControlsWidth(compact: compact),
            fadeWidth: fadeWidth
        ) {
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: stops.fadeStart),
                    .init(color: .clear, location: stops.fadeEnd),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        } else {
            Color.black
        }
    }

    /// The row's one status mark (see the type comment), in the fixed leading slot.
    @ViewBuilder private func statusMark(showsUnreadDot: Bool, compact: Bool) -> some View {
        let slot: CGFloat = compact ? 10 : PCodeSidebarLayout.rowStatusSlot
        Group {
            if isDraft {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: compact ? 9 : 10, weight: .medium))
                    .foregroundStyle(.secondary)
            } else if showsUnreadDot {
                PCodeUnreadDot(size: compact ? 5.5 : 7)
                    .help("Unread response")
            } else {
                PCodeActivityIndicator(
                    activity: activity, failureHelp: failureHelp, attention: attention, compact: compact)
            }
        }
        .frame(width: slot, height: slot)
    }

    /// At rest these sit beside a folder row's title, or below it for Status and Recent.
    @ViewBuilder private func restingTrailingControls(compact: Bool) -> some View {
        if let entry = forkEntry, let onToggleForkCollapse {
            switch entry.collapseControl {
            case .manual(let count, true):
                forkCollapsePill(
                    count: count,
                    isCollapsed: true,
                    compact: compact,
                    helpText: "Show \(count) forked session\(count == 1 ? "" : "s")",
                    action: onToggleForkCollapse
                )
            case .activeQuiet(let count, false):
                forkCollapsePill(
                    count: count,
                    isCollapsed: true,
                    compact: compact,
                    helpText: "Show \(count) idle fork\(count == 1 ? "" : "s")",
                    action: onToggleForkCollapse
                )
            case .none, .manual(_, false), .activeQuiet(_, true):
                EmptyView()
            }
        }
        if let browserPane, let onOpenBrowser {
            PCodeSidebarBrowserIndicator(
                pane: browserPane,
                compact: compact,
                action: onOpenBrowser
            )
        }
        if let scheduleTitle {
            Image(systemName: "clock")
                .font(.system(size: compact ? 7.5 : 8.5, weight: .medium))
                .foregroundStyle(isSelected ? Color.primary.opacity(0.85) : Color.secondary.opacity(0.85))
                .frame(width: compact ? 13 : 14, height: compact ? 13 : 15)
                .help("Scheduled: \(scheduleTitle)")
                .accessibilityHidden(true)
        }
        if isPinned, onTogglePin != nil {
            Image(systemName: "pin.fill")
                .font(.system(size: compact ? 7.5 : 8.5, weight: .medium))
                .foregroundStyle(isSelected ? Color.primary.opacity(0.85) : Color.secondary.opacity(0.85))
                .frame(width: compact ? 13 : 14, height: compact ? 13 : 15)
                .accessibilityHidden(true)
        }
        if let ageText, !ageText.isEmpty {
            Text(ageText)
                .font(compact ? .system(size: 10) : .caption)
                .monospacedDigit()
                .foregroundStyle(Color.secondary.opacity(compact ? 0.68 : 0.85))
                .lineLimit(1)
                .fixedSize()
                .accessibilityHidden(true)
        }
    }

    /// Trailing hover overlay: fork toggle (collapsed or expanded), browser indicator,
    /// compact pin toggle, and the … session menu.
    @ViewBuilder private func hoverTrailingControls(compact: Bool) -> some View {
        HStack(spacing: compact ? 2 : 3) {
            if let entry = forkEntry, let onToggleForkCollapse {
                switch entry.collapseControl {
                case .none:
                    EmptyView()
                case .manual(let count, let isCollapsed):
                    forkCollapsePill(
                        count: count,
                        isCollapsed: isCollapsed,
                        compact: compact,
                        helpText: isCollapsed
                            ? "Show \(count) forked session\(count == 1 ? "" : "s")"
                            : "Collapse forked sessions",
                        action: onToggleForkCollapse
                    )
                case .activeQuiet(let count, let isExpanded):
                    forkCollapsePill(
                        count: count,
                        isCollapsed: !isExpanded,
                        compact: compact,
                        helpText: isExpanded
                            ? "Hide idle forks"
                            : "Show \(count) idle fork\(count == 1 ? "" : "s")",
                        action: onToggleForkCollapse
                    )
                }
            }
            if let browserPane, let onOpenBrowser {
                PCodeSidebarBrowserIndicator(
                    pane: browserPane,
                    compact: compact,
                    action: onOpenBrowser
                )
            }
            if PCodeSidebarRowLayout.showsMarkReadButton(unread: unread, hasAction: onMarkRead != nil),
               let onMarkRead {
                Button(action: onMarkRead) {
                    Image(systemName: PCodeSidebarRowLayout.markReadSymbol)
                        .font(.system(size: compact ? 8 : 9, weight: .medium))
                        .foregroundStyle(
                            markReadHovered
                                ? Color.primary.opacity(0.95)
                                : Color.secondary
                        )
                        .frame(width: compact ? 15 : 16, height: compact ? 14 : 16)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(markReadHovered ? 0.12 : 0))
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { markReadHovered = $0 }
                .help("Mark as read")
                .accessibilityLabel("Mark as read")
            }
            if let onTogglePin {
                Button(action: onTogglePin) {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.system(size: compact ? 8 : 9, weight: .medium))
                        .foregroundStyle(
                            isPinned || pinHovered
                                ? Color.primary.opacity(isSelected || pinHovered ? 0.95 : 0.85)
                                : Color.secondary
                        )
                        .frame(width: compact ? 15 : 16, height: compact ? 14 : 16)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(pinHovered ? 0.12 : 0))
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { pinHovered = $0 }
                .help(isPinned ? "Unpin session" : "Pin session")
                .accessibilityLabel(isPinned ? "Unpin session" : "Pin session")
            }
            if let onArchive {
                Button(action: onArchive) {
                    Image(systemName: "archivebox")
                        .font(.system(size: compact ? 8.5 : 9.5, weight: .medium))
                        .foregroundStyle(
                            archiveHovered
                                ? Color.primary.opacity(0.95)
                                : Color.secondary
                        )
                        .frame(width: compact ? 15 : 16, height: compact ? 14 : 16)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(archiveHovered ? 0.12 : 0))
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { archiveHovered = $0 }
                .help("Archive session")
                .accessibilityLabel("Archive session")
            }
            Menu {
                actions()
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: compact ? 9.5 : 10.5, weight: .medium))
                    .foregroundStyle(Color.secondary)
                    .frame(width: compact ? 14 : 15, height: compact ? 13 : 15)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Session actions")
        }
    }

    private func forkCollapsePill(
        count: Int,
        isCollapsed: Bool,
        compact: Bool,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 2) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: compact ? 7 : 7.5, weight: .semibold))
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: compact ? 7.5 : 8, weight: .medium))
                Text("\(count)")
                    .font(.system(size: compact ? 9 : 9.5, weight: .medium, design: .rounded))
                    .monospacedDigit()
            }
            .foregroundStyle(isCollapsed ? Color.primary.opacity(0.85) : Color.secondary)
            .padding(.horizontal, compact ? 3.5 : 4)
            .frame(height: compact ? 13 : 15)
            .background(
                Capsule().fill(
                    Color.primary.opacity(isCollapsed ? 0.1 : 0.08)
                )
            )
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(helpText)
    }
}

/// Compact tree-connected disclosure button shown beneath a parent's active forks in
/// `Inbox` / `Running` to reveal folded idle siblings inline.
private struct PCodeSidebarQuietForksRow: View {
    let toggle: PCodeSidebarForkTree.QuietToggle
    let onExpand: () -> Void
    @State private var hovering = false

    private var label: String {
        let count = toggle.hiddenTotalCount
        return count == 1 ? "1 idle fork" : "\(count) idle forks"
    }

    var body: some View {
        let pillLeadingX = PCodeSidebarForkTree.pillLeadingX(forDepth: toggle.depth)
        Button(action: onExpand) {
            HStack(spacing: 3.5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 7.5, weight: .semibold))
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(minHeight: 14)
            .foregroundStyle(Color.secondary.opacity(hovering ? 1.0 : 0.72))
            .padding(.leading, PCodeSidebarForkTree.nestedPillLeadingPadding)
            .padding(.trailing, PCodeSidebarLayout.rowPadding)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(hovering ? Color.primary.opacity(0.06) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .padding(.leading, pillLeadingX)
        .padding(.top, PCodeSidebarForkTree.nestedRowTopGap)
        .overlay(alignment: .leading) {
            PCodeSidebarForkRail(
                depth: toggle.depth,
                isFirstSibling: toggle.isFirstSibling,
                isLastSibling: toggle.isLastSibling,
                ancestorHasMoreSiblings: toggle.ancestorHasMoreSiblings,
                topInset: PCodeSidebarForkTree.nestedRowTopGap,
                isHovered: hovering
            )
        }
        .help("Show \(label)")
        .accessibilityLabel("Show \(label)")
    }
}

/// Owns the local keyDown monitor for `PCodeProjectLauncher` so it cleans up on teardown.
private final class PCodePickerKeyMonitor: ObservableObject {
    private var monitor: Any?
    var handler: ((NSEvent) -> NSEvent?)?

    func start() {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handler?(event) ?? event
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    deinit { stop() }
}

/// Unified Project Command Center: rendered inline as the empty-state launcher
/// when no session is open, or as a floating ⌘⇧N overlay over an active session.
///
/// - Fuzzy-filters known projects, or lists filesystem subdirectories when typing `/` or `~/`.
/// - `Tab` completes filesystem paths (and drills into a selected project's subdirectories).
/// - `↩` starts a new session in the selected project.
/// - `⌘↩` pins/adds the selected project to the sidebar without starting a session.
/// - `⌘O` opens the selected project in the external editor (`PCodeExternalEditor.openDirectory`).
/// - Browse… opens the macOS folder chooser (`NSOpenPanel`); folders can also be dropped onto the card.
private struct PCodeProjectLauncher: View {
    enum Mode {
        case inline
        case overlay
    }

    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var workspace: PCodeWorkspace
    let mode: Mode

    @StateObject private var keyMonitor = PCodePickerKeyMonitor()
    @State private var query = ""
    @State private var cachedPathSuggestions: [String] = []
    @State private var selectedIndex = 0
    @State private var hoveredID: String?
    @State private var isDropTargeted = false
    @State private var statusBanner: String?
    @State private var statusClearWork: DispatchWorkItem?
    @FocusState private var searchFocused: Bool

    private var filteredCandidates: [PCodeDirectoryCandidate] {
        let base = workspace.pickerCandidates
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return base }

        if PCodePathCompleter.isPathQuery(query) {
            let knownByPath = Dictionary(base.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
            let home = PCodeWorkspace.normalizePath(NSHomeDirectory())
            var result: [PCodeDirectoryCandidate] = []
            var seen: Set<String> = []

            for path in cachedPathSuggestions where seen.insert(path).inserted {
                if let known = knownByPath[path] {
                    result.append(known)
                } else {
                    let last = (path as NSString).lastPathComponent
                    result.append(PCodeDirectoryCandidate(
                        path: path,
                        name: path == home ? "~" : (last.isEmpty ? path : last),
                        abbreviatedPath: PCodeWorkspace.abbreviatePath(path),
                        openCount: 0,
                        recentCount: 0,
                        isCurrent: false,
                        isPinned: false,
                        isRawPath: true))
                }
            }
            return result
        }

        let terms = PCodePickMatch.terms(trimmed)
        return base.filter { candidate in
            let texts = [
                PCodePickMatch.casefold(candidate.name),
                PCodePickMatch.casefold(candidate.abbreviatedPath),
                PCodePickMatch.casefold(candidate.path),
            ]
            return PCodePickMatch.matches(texts, terms: terms, fuzzy: true)
        }
    }

    private func refreshPathSuggestions(for newQuery: String) {
        if PCodePathCompleter.isPathQuery(newQuery) {
            cachedPathSuggestions = PCodePathCompleter.directorySuggestions(for: newQuery)
        } else if !cachedPathSuggestions.isEmpty {
            cachedPathSuggestions = []
        }
    }

    private var cardBackground: Color {
        Color(nsColor: NSColor(ghostty.config.backgroundColor).blended(
            withFraction: 0.08, of: .white) ?? .windowBackgroundColor)
    }

    var body: some View {
        let items = filteredCandidates
        let activeIndex = items.isEmpty ? 0 : min(selectedIndex, items.count - 1)

        Group {
            switch mode {
            case .overlay:
                launcherCard(items: items, activeIndex: activeIndex)
                    .frame(width: 500)
                    .shadow(color: .black.opacity(0.35), radius: 20, y: 10)
                    .padding(.top, 72)

            case .inline:
                VStack(spacing: 18) {
                    VStack(spacing: 4) {
                        Text("Open a project")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("Press ↩ to start a session, type a path with Tab completion, or drop a folder here.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 24)

                    launcherCard(items: items, activeIndex: activeIndex)
                        .frame(maxWidth: 520)
                        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 36)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        }
        .onChange(of: query) { newQuery in
            refreshPathSuggestions(for: newQuery)
            selectedIndex = 0
        }
        .onChange(of: items.count) { count in
            if count == 0 {
                selectedIndex = 0
            } else if selectedIndex >= count {
                selectedIndex = count - 1
            }
        }
        .onChange(of: workspace.launcherFocusTrigger) { _ in
            if mode == .inline {
                DispatchQueue.main.async { searchFocused = true }
            }
        }
        .onAppear {
            refreshPathSuggestions(for: query)
            selectedIndex = 0
            DispatchQueue.main.async { searchFocused = true }
            keyMonitor.handler = handleKeyEvent
            keyMonitor.start()
        }
        .onDisappear {
            statusClearWork?.cancel()
            statusClearWork = nil
            keyMonitor.stop()
            keyMonitor.handler = nil
        }
    }

    private func launcherCard(items: [PCodeDirectoryCandidate], activeIndex: Int) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Filter projects or type a path…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .focused($searchFocused)
                    .onSubmit {
                        let currentItems = filteredCandidates
                        let idx = currentItems.isEmpty ? 0 : min(selectedIndex, currentItems.count - 1)
                        if currentItems.indices.contains(idx) {
                            selectCandidate(currentItems[idx])
                        }
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            if items.isEmpty {
                VStack(spacing: 6) {
                    Text("No matching projects")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("Type a path like ~/p/app (Tab to complete) or click Browse….")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                candidateRow(item, isSelected: index == activeIndex)
                                    .id(item.id)
                                    .onHover { inside in
                                        hoveredID = inside ? item.id : (hoveredID == item.id ? nil : hoveredID)
                                    }
                                    .onTapGesture {
                                        selectCandidate(item)
                                    }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: mode == .inline ? 340 : 280)
                    .onChange(of: activeIndex) { newIndex in
                        if items.indices.contains(newIndex) {
                            proxy.scrollTo(items[newIndex].id, anchor: .center)
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 10) {
                if let statusBanner {
                    HStack(spacing: 5) {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                        Text(statusBanner)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                } else {
                    Text(workspace.pickerDraft == nil ? "↩ session" : "↩ move draft")
                    Text("⌘↩ pin")
                    Text("⌘O editor")
                    Text("⇥ complete")
                    if mode == .overlay {
                        Text("esc close")
                    }
                }
                Spacer(minLength: 8)
                Button {
                    browseFromPicker()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                        Text("Browse…")
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background {
                if mode == .overlay {
                    Button("") { workspace.dismissDirectoryPicker() }
                        .keyboardShortcut(.cancelAction)
                        .opacity(0)
                        .frame(width: 0, height: 0)
                }
            }
        }
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                    isDropTargeted ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.14),
                    lineWidth: isDropTargeted ? 2 : 1
                )
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        .onTapGesture { searchFocused = true }
    }

    private func browseFromPicker() {
        workspace.browseForFolder(startSession: true) {
            searchFocused = true
        }
    }

    private func candidateRow(_ item: PCodeDirectoryCandidate, isSelected: Bool) -> some View {
        let showPinButton = (isSelected || hoveredID == item.id) && !item.isPinned
        return HStack(spacing: 10) {
            Image(systemName: item.isRawPath ? "folder.badge.plus" : "folder.fill")
                .font(.system(size: 13))
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if item.isCurrent {
                        Text("current")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.08))
                            .clipShape(Capsule())
                    } else if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .help("Pinned in sidebar")
                    }
                }
                Text(item.abbreviatedPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            if showPinButton {
                Button {
                    pinCandidate(item)
                } label: {
                    Image(systemName: "pin")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Add project to sidebar (⌘↩)")
            }

            if item.isRawPath {
                Text("Open path")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                let parts = [
                    item.openCount > 0 ? "\(item.openCount) open" : nil,
                    item.recentCount > 0 ? "\(item.recentCount) saved" : nil,
                ].compactMap { $0 }
                if !parts.isEmpty {
                    Text(parts.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private func selectCandidate(_ item: PCodeDirectoryCandidate) {
        guard workspace.addFolder(item.path) else {
            NSSound.beep()
            return
        }
        workspace.newSession(directory: item.path, fromPicker: true)
    }

    private func openCandidateInEditor(_ item: PCodeDirectoryCandidate) {
        var isDir: ObjCBool = false
        let path = PCodeWorkspace.normalizePath(item.path)
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue,
              PCodeExternalEditor.openDirectory(path: path)
        else {
            NSSound.beep()
            return
        }
        if mode == .overlay {
            workspace.dismissDirectoryPicker()
        } else {
            showStatus("Opened \(item.name) in editor")
        }
    }

    private func pinCandidate(_ item: PCodeDirectoryCandidate) {
        if workspace.addFolder(item.path) {
            showStatus("Pinned \(item.name) to sidebar")
        }
        searchFocused = true
    }

    private func showStatus(_ message: String) {
        statusClearWork?.cancel()
        statusBanner = message
        let work = DispatchWorkItem {
            statusBanner = nil
            statusClearWork = nil
        }
        statusClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    private func completePath() {
        let items = filteredCandidates
        let idx = items.isEmpty ? 0 : min(selectedIndex, items.count - 1)
        let selectedPath = items.indices.contains(idx) ? items[idx].path : nil
        guard let result = PCodePathCompleter.complete(query: query, selectedPath: selectedPath) else {
            searchFocused = true
            return
        }
        query = result.completed
        refreshPathSuggestions(for: result.completed)
        searchFocused = true
        let cursorLocation = result.completed.utf16.count
        DispatchQueue.main.async {
            if let editor = workspace.window?.firstResponder as? NSTextView {
                let safeLocation = min(cursorLocation, (editor.string as NSString).length)
                editor.setSelectedRange(NSRange(location: safeLocation, length: 0))
            }
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    url = direct
                } else {
                    url = nil
                }
                guard let url else { return }
                let path = url.standardizedFileURL.path
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                    return
                }
                DispatchQueue.main.async {
                    workspace.addFolder(path)
                    workspace.newSession(directory: path, fromPicker: true)
                }
            }
            break
        }
        return accepted
    }

    private func handleKeyEvent(_ event: NSEvent) -> NSEvent? {
        // Let modal sheets (like NSOpenPanel), Peek, and other windows handle their own keys.
        guard event.window === workspace.window,
              event.window?.attachedSheet == nil,
              !workspace.peek.isShowing
        else { return event }
        // In inline mode, only intercept while the launcher search field has focus
        // (so keys typed into a session's terminal stay untouched).
        if mode == .inline && (workspace.showingDirectoryPicker || workspace.selectedPane != nil || !searchFocused) {
            return event
        }
        // Don't hijack keys during IME composition.
        if let client = event.window?.firstResponder as? NSTextInputClient, client.hasMarkedText() {
            return event
        }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased()

        // Bare Escape (quick-add above the picker closes first, in the window's monitor)
        if flags.isEmpty && event.keyCode == 53 {
            if workspace.showingQuickAddTask {
                return event
            }
            if !query.isEmpty {
                query = ""
                searchFocused = true
                return nil
            }
            if mode == .overlay {
                workspace.dismissDirectoryPicker()
                return nil
            }
            return event
        }
        // ⌘O -> open the selected project in the external editor
        if flags == .command && chars == "o" {
            let items = filteredCandidates
            let idx = items.isEmpty ? 0 : min(selectedIndex, items.count - 1)
            if items.indices.contains(idx) {
                openCandidateInEditor(items[idx])
            } else {
                NSSound.beep()
            }
            return nil
        }
        // Bare Up arrow or Ctrl+P
        if (flags.isEmpty && event.keyCode == 126) || (flags == .control && chars == "p") {
            let items = filteredCandidates
            if !items.isEmpty {
                let idx = min(selectedIndex, items.count - 1)
                selectedIndex = (idx - 1 + items.count) % items.count
            }
            return nil
        }
        // Bare Down arrow or Ctrl+N
        if (flags.isEmpty && event.keyCode == 125) || (flags == .control && chars == "n") {
            let items = filteredCandidates
            if !items.isEmpty {
                let idx = min(selectedIndex, items.count - 1)
                selectedIndex = (idx + 1) % items.count
            }
            return nil
        }
        // ⌘Return / ⌘Keypad Enter -> pin/add project to sidebar without starting a session
        if flags == .command && (event.keyCode == 36 || event.keyCode == 76) {
            let items = filteredCandidates
            let idx = items.isEmpty ? 0 : min(selectedIndex, items.count - 1)
            if items.indices.contains(idx) {
                pinCandidate(items[idx])
            }
            return nil
        }
        // Bare Return / Keypad Enter -> start new session in selected project
        if flags.isEmpty && (event.keyCode == 36 || event.keyCode == 76) {
            let items = filteredCandidates
            let idx = items.isEmpty ? 0 : min(selectedIndex, items.count - 1)
            if items.indices.contains(idx) {
                selectCandidate(items[idx])
            }
            return nil
        }
        // Bare Tab -> filesystem path completion (or drill into selected project)
        if flags.isEmpty && event.keyCode == 48 {
            completePath()
            return nil
        }
        return event
    }
}

/// A session's conversation status: a turn running is an accent dot with an orbiting arc,
/// waiting on user input is amber, failed/incomplete is red, and idle draws nothing.
/// Waiting on a `notify_user` flag draws that kind's glyph in its colour instead of the
/// amber dot (question, blocked, incomplete), since a dot this small can't carry three
/// colours apart and red already means a failed turn.
/// It shares the row's leading slot with the unread dot and takes precedence: a busy or
/// failed row with an unread response shows its activity, and only its full-contrast
/// title says it is unread.
struct PCodeActivityIndicator: View {
    var activity: PCodeSessionPane.Activity?
    var failureHelp: String? = nil
    var attention: PCodeSessionAttention? = nil
    var compact: Bool = false

    var body: some View {
        let dotSize: CGFloat = compact ? 5.5 : 6
        switch (activity, attention) {
        case (.running?, _):
            PCodeRunningDot()
                .accessibilityLabel("Running")
        case (.waiting?, let attention?):
            Image(systemName: attention.symbolName)
                .font(.system(size: compact ? 9 : 10.5, weight: .semibold))
                .foregroundStyle(attention.tintColor)
                .help(attention.statusHelp)
                .accessibilityLabel(attention.statusHelp)
        case (.waiting?, nil):
            Circle().fill(Color.orange).frame(width: dotSize, height: dotSize)
                .help("Waiting for your input")
                .accessibilityLabel("Waiting for input")
        case (.failed?, _):
            Circle().fill(Color.red).frame(width: dotSize, height: dotSize)
                .help(failureHelp ?? "Failed or incomplete turn")
                .accessibilityLabel(failureHelp ?? "Failed or incomplete turn")
        case (.idle?, _), (nil, _):
            Color.clear
                .accessibilityHidden(true)
        }
    }
}

/// The pane's boot cover. A resumed session's is sized like the dock card, from
/// the same cell height and rows the transcript reserves room for, so the two
/// always agree and the card's arrival moves nothing.
private struct PCodePaneStartupOverlay: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var surface: Ghostty.SurfaceView
    @ObservedObject var dock: PCodeDock

    var body: some View {
        let cell = surface.cellSize.height > 0 ? surface.cellSize.height : 18
        PCodeStartupOverlay(
            isReady: pane.isReady,
            label: (pane.projectPath as NSString).lastPathComponent,
            resuming: pane.resuming,
            compactCardHeight: pane.resuming ? PCodeDock.cardHeight(rows: dock.rows, cell: cell) : nil)
    }
}

/// A session: pcode's terminal with everything pcode lays over it, and the bottom shell.
struct PCodeSessionPaneView: View {
    @ObservedObject var pane: PCodeSessionPane
    var showInspector = true
    /// True where the pane has a Session Inspector (either embedded or hoisted by the
    /// workspace) so strip actions like background jobs can jump into it; nil defaults to `showInspector`.
    var canOpenInspector: Bool? = nil
    /// False for a non-interactive snapshot; true for active panes and interactive Peek.
    var interactive = true
    /// Fired on composer/popover interaction when mounted in Peek.
    var onInteract: (() -> Void)? = nil
    /// Optional background override (e.g. Conductor's lifted side-card surface).
    var surfaceBackground: NSColor? = nil
    @EnvironmentObject var ghostty: Ghostty.App
    @Environment(\.pcodeWorkspace) private var workspace
    /// The shell's height, set by dragging its top edge; shared by every session.
    @AppStorage("PCodeWorkspaceShellHeight") private var shellHeight: Double = 200
    @State private var dragStart: Double?
    private static let minShell: CGFloat = 80
    /// pcode's own pane keeps at least this much above the shell.
    private static let minSession: CGFloat = 200

    var body: some View {
        if showInspector {
            PCodeInspectorSplit(pane: pane) {
                paneContent
            }
        } else {
            paneContent
        }
    }

    /// Whether this pane has an inspector that strip actions can open.
    var effectiveCanOpenInspector: Bool { canOpenInspector ?? showInspector }

    private var paneContent: some View {
        GeometryReader { geometry in
            let maxShell = max(Self.minShell, geometry.size.height - Self.minSession)
            VStack(spacing: 0) {
                if interactive, let workspace {
                    PCodeSessionAttentionHost(workspace: workspace, pane: pane)
                }
                ZStack {
                    if let surface = pane.surface {
                        Ghostty.InspectableSurface(surfaceView: surface, isSplit: false)
                        PCodeSurfaceOverlay(surfaceView: surface)
                        PCodePaneStartupOverlay(pane: pane, surface: surface, dock: surface.pcodeDock)
                    } else if let composer = pane.composer {
                        PCodeNativeSessionPaneContent(
                            pane: pane,
                            session: composer,
                            interactive: interactive,
                            canOpenInspector: effectiveCanOpenInspector,
                            onInteract: onInteract,
                            surfaceBackground: surfaceBackground)
                    }
                }
                if pane.shellVisible, let shell = pane.shell {
                    handle(maxShell: maxShell)
                    Ghostty.SurfaceWrapper(surfaceView: shell, isSplit: false)
                        .id(ObjectIdentifier(shell))
                        .frame(height: min(maxShell, max(Self.minShell, shellHeight)))
                }
            }
        }
    }

    /// The shell's top edge: a hairline to see, a taller strip to drag.
    private func handle(maxShell: CGFloat) -> some View {
        Rectangle()
            .fill(ghostty.config.splitDividerColor)
            .frame(height: 1)
            .overlay(
                Color.clear
                    .frame(height: 9)
                    .contentShape(Rectangle())
                    .backport.pointerStyle(.resizeUpDown)
                    .onHover { inside in
                        if #available(macOS 15, *) { return }
                        if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(coordinateSpace: .global)
                            .onChanged { gesture in
                                let start = dragStart ?? shellHeight
                                dragStart = start
                                shellHeight = min(maxShell, max(Self.minShell, start - gesture.translation.height))
                            }
                            .onEnded { _ in dragStart = nil }
                    )
            )
            .zIndex(1)
    }
}

enum PCodeDestinationLayout {
    static let toggleWidth: CGFloat = PCodeChromeStyle.titleBarIconWidth
    static let dividerWidth: CGFloat = PCodeChromeStyle.titleBarDividerWidth

    static func sidebarVisible(autoHide: Bool, revealed: Bool) -> Bool {
        !autoHide || revealed
    }

    static func compactWidth(sidebarVisible: Bool, boardEnabled: Bool) -> CGFloat {
        sidebarVisible ? 0 : toggleWidth * (boardEnabled ? 3 : 2) + dividerWidth
    }
}

/// Pure layout metrics for the window title bar's trailing window zone.
enum PCodeWindowTitleBarMetrics {
    static let toggleWidth = PCodeDestinationLayout.toggleWidth
    static let toggleSpacing: CGFloat = 2
    static let trailingInset: CGFloat = 12
    static let dividerWidth = PCodeDestinationLayout.dividerWidth

    /// Width reserved on the trailing edge before centre/browser content must end:
    /// compact destinations (collapsed sidebar only), the bell, and Shell + Inspector
    /// while a session is on screen. A hairline divider separates the browser toolbar.
    static func trailingClearance(
        sidebarVisible: Bool,
        boardEnabled: Bool,
        sessionVisible: Bool,
        showingBrowserToolbar: Bool
    ) -> CGFloat {
        let toggles = CGFloat(sessionVisible ? 3 : 1) * toggleWidth
        let destinations = PCodeDestinationLayout.compactWidth(sidebarVisible: sidebarVisible, boardEnabled: boardEnabled)
        let leadingGap = showingBrowserToolbar ? dividerWidth : 4
        return (trailingInset - 4) + toggles + destinations + leadingGap
    }
}

/// Custom opaque top title bar that sits in the window's traffic-light strip
/// (`.fullSizeContentView` + hidden system title, no NSToolbar / no glass).
/// Uses a three-zone layout: project/worktree pill on the left, centered active
/// session title + activity indicator, and model + telemetry pills on the right.
private struct PCodeWindowTitleBar: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var workspace: PCodeWorkspace
    /// Redraw the hints that name a shortcut when the user rebinds it.
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared
    @ObservedObject private var taskBoard = PCodeTaskBoardVisibility.shared
    @Environment(\.controlActiveState) private var controlActiveState
    @AppStorage(PCodeNotificationSettings.badgeKey) private var showBadge = true
    @State private var titleBarWidth: CGFloat = 0

    private var leadingClearance: CGFloat {
        workspace.isFullScreen ? 16 : workspace.trafficLightClearance
    }

    private var titlebarColorScheme: ColorScheme {
        NSColor(ghostty.config.backgroundColor).isLightColor ? .light : .dark
    }

    private static let toggleWidth: CGFloat = PCodeWindowTitleBarMetrics.toggleWidth
    private static let toggleSpacing: CGFloat = PCodeWindowTitleBarMetrics.toggleSpacing
    private static let trailingInset: CGFloat = PCodeWindowTitleBarMetrics.trailingInset

    private var sessionVisible: Bool {
        !workspace.isGlobalBrowserFullWidth && !workspace.showingBoard
    }

    /// Where the trailing titlebar content ends before the window-level controls.
    private var trailingClearance: CGFloat {
        PCodeWindowTitleBarMetrics.trailingClearance(
            sidebarVisible: workspace.sidebarVisible,
            boardEnabled: taskBoard.enabled,
            sessionVisible: sessionVisible,
            showingBrowserToolbar: showingBrowserToolbar
        )
    }

    private var showingGlobalBrowserTitle: Bool {
        workspace.showingGlobalBrowser && !workspace.isGlobalBrowserPoppedOut && !workspace.showingBoard
    }

    private var showingBrowserToolbar: Bool {
        showingGlobalBrowserTitle && workspace.globalBrowserSplitTabIDs.isEmpty
    }

    private var browserLeadingClearance: CGFloat {
        let baseLeading = leadingClearance - 4 + Self.toggleWidth + 8
        let effectiveSidebar = titleBarWidth > 0
            ? workspace.effectiveSidebarWidth(in: titleBarWidth)
            : workspace.sidebarWidth
        return PCodeBrowserTitleBarLayout.browserLeadingClearance(
            baseLeading: baseLeading,
            sidebarVisible: workspace.sidebarVisible,
            sidebarWidth: effectiveSidebar
        )
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            PCodeChromeStyle.frameBackground(for: NSColor(ghostty.config.backgroundColor))
                .allowsHitTesting(false)

            Group {
                let leading = leadingClearance - 4 + 3 * Self.toggleWidth + 2 * Self.toggleSpacing + 8
                let trailing = trailingClearance
                if showingBrowserToolbar {
                    PCodeBrowserTitleBarChrome(
                        workspace: workspace,
                        store: workspace.displayedBrowserStore,
                        leadingClearance: browserLeadingClearance,
                        trailingClearance: trailing
                    )
                } else if showingGlobalBrowserTitle {
                    PCodeGlobalBrowserTitleContent(
                        store: workspace.displayedBrowserStore,
                        leadingClearance: leading,
                        trailingClearance: trailing
                    )
                } else if let pane = workspace.selectedPane {
                    PCodeActiveSessionTitleContent(
                        pane: pane,
                        workspace: workspace,
                        usageStore: workspace.usageStore,
                        leadingClearance: leading,
                        trailingClearance: trailing
                    )
                    .id(pane.id)
                } else {
                    PCodeEmptyTitleContent(
                        workspace: workspace,
                        usageStore: workspace.usageStore,
                        leadingClearance: leading,
                        trailingClearance: trailing
                    )
                }
            }
            .opacity(controlActiveState == .inactive ? 0.55 : 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 0) {
                HStack(spacing: Self.toggleSpacing) {
                    titleBarToggle(
                        "sidebar.left",
                        active: workspace.sidebarAutoHide,
                        help: PCodeShortcutAction.toggleSidebarAutoHide.help(
                            workspace.sidebarAutoHide ? "Keep sidebar visible" : "Auto-hide sidebar")
                    ) { workspace.toggleSidebarAutoHide() }
                    // Browser supplies page history here; avoid two indistinguishable arrow pairs.
                    if !showingBrowserToolbar {
                        titleBarToggle("chevron.left", help: PCodeShortcutAction.navigateBack.help("Back"), action: { workspace.navigateBack() })
                            .disabled(!workspace.canNavigateBack)
                        titleBarToggle("chevron.right", help: PCodeShortcutAction.navigateForward.help("Forward"), action: { workspace.navigateForward() })
                            .disabled(!workspace.canNavigateForward)
                    }
                }
                .padding(.leading, leadingClearance - 4)

                Spacer(minLength: 0)
                if showingBrowserToolbar {
                    PCodeTitleBarDivider()
                }
                // Session-only toggles sit leftmost so the destinations and bell stay put
                // when switching to Browser or Board removes them.
                if sessionVisible {
                    if let pane = workspace.selectedPane {
                        PaneToggles(
                            pane: pane,
                            inspector: pane.inspectorState,
                            drawer: pane.composer?.btwDrawer ?? .empty,
                            content: trailingToggles
                        )
                    } else {
                        trailingToggles(false, false)
                    }
                }
                if !workspace.sidebarVisible {
                    PCodeWorkspaceDestinations(
                        workspace: workspace, registry: workspace.browserRegistry,
                        boardEnabled: taskBoard.enabled, compact: true
                    )
                    PCodeTitleBarDivider()
                }
                // Keep Bell outside `if let pane` so its popover identity survives 0 <-> 1+ pane transitions.
                PCodeNotificationBell(watcher: workspace.notificationWatcher)
                    .onChange(of: showBadge, initial: true) { workspace.updateDockBadge() }
            }
            .padding(.trailing, Self.trailingInset - 4)
            .opacity(controlActiveState == .inactive ? 0.55 : 1)
            .frame(maxHeight: .infinity)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { next in
            guard next.isFinite, abs(next - titleBarWidth) >= 1 else { return }
            titleBarWidth = next
        }
        .environment(\.colorScheme, titlebarColorScheme)
        .frame(height: workspace.titlebarHeight)
    }

    // These changes are published by the pane and its panels, not by the workspace.
    private struct PaneToggles<Content: View>: View {
        @ObservedObject var pane: PCodeSessionPane
        @ObservedObject var inspector: PCodeInspectorState
        @ObservedObject var drawer: PCodeDrawer
        let content: (Bool, Bool) -> Content

        var body: some View {
            content(pane.shellVisible, inspector.isOpen && !drawer.isOpen)
        }
    }

    /// Shell and Inspector act on the visible session, so they only appear with one.
    @ViewBuilder
    private func trailingToggles(_ shellOpen: Bool, _ inspectorOpen: Bool) -> some View {
        let conductorDocked = workspace.showingConductor && !workspace.isConductorPoppedOut
        titleBarToggle("terminal", active: shellOpen, help: PCodeShortcutAction.toggleShell.help("Toggle the shell under this session")) {
            workspace.toggleShell()
        }
        .disabled(workspace.selectedPane == nil)
        titleBarToggle("sidebar.right", active: inspectorOpen && !conductorDocked,
                       help: PCodeShortcutAction.toggleInspector.help("Toggle Session Inspector")) {
            workspace.toggleInspector()
        }
        .disabled(workspace.selectedPane == nil)
    }

    private func titleBarToggle(
        _ systemName: String,
        active: Bool = false,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(PCodeChromeStyle.titleBarIconFont)
                .frame(width: Self.toggleWidth, height: PCodeChromeStyle.titleBarControlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(PCodeTitleBarButtonStyle(active: active))
        .help(help)
        .accessibilityLabel(PCodeWorkspaceView.accessibilityLabel(fromHelp: help))
    }
}

/// Pure horizontal layout math for the three-zone window title bar:
/// places leading and trailing pill clusters at the outer edges, centers the
/// session title over the full window when there is room, and smoothly shifts
/// it into the available gap when the window narrows.
enum PCodeTitleBarGeometry {
    struct Placement: Equatable {
        let leadingX: CGFloat
        let leadingWidth: CGFloat
        let centerX: CGFloat
        let centerWidth: CGFloat
        let trailingX: CGFloat
        let trailingWidth: CGFloat
    }

    static func resolve(
        availableWidth: CGFloat,
        leadingInset: CGFloat,
        trailingInset: CGFloat,
        leadingIdeal: CGFloat,
        centerIdeal: CGFloat,
        trailingIdeal: CGFloat,
        leadingMin: CGFloat = 0,
        trailingMin: CGFloat = 0,
        spacing: CGFloat = 12
    ) -> Placement {
        let avail = max(0, availableWidth)
        let hasLeading = leadingIdeal > 0
        let hasCenter = centerIdeal > 0
        let hasTrailing = trailingIdeal > 0

        let minCenter = hasCenter ? min(centerIdeal, 180) : 0
        let effectiveLeadingMin = hasLeading ? min(leadingIdeal, max(0, leadingMin)) : 0
        let effectiveTrailingMin = hasTrailing ? min(trailingIdeal, max(0, trailingMin)) : 0
        let reservedLeading = hasLeading ? max(effectiveLeadingMin, min(leadingIdeal, 80)) : 0

        let gapForLeading: CGFloat = (hasLeading && hasCenter) ? spacing : 0
        let gapForTrailing: CGFloat = (hasTrailing && (hasCenter || hasLeading)) ? spacing : 0

        let trailingBudget = max(0, avail - minCenter - reservedLeading - gapForLeading - gapForTrailing)
        let trailingWidth: CGFloat
        if !hasTrailing || (effectiveTrailingMin > 0 && trailingBudget < effectiveTrailingMin) {
            trailingWidth = 0
        } else {
            trailingWidth = min(trailingIdeal, trailingBudget)
        }

        let gapAfterTrailing: CGFloat = (trailingWidth > 0 && (hasCenter || hasLeading)) ? spacing : 0
        let leadingBudget = max(0, avail - trailingWidth - minCenter - gapForLeading - gapAfterTrailing)
        let leadingWidth: CGFloat
        if !hasLeading || (effectiveLeadingMin > 0 && leadingBudget < effectiveLeadingMin) {
            leadingWidth = 0
        } else {
            leadingWidth = min(leadingIdeal, leadingBudget)
        }

        let leftEdge = leadingWidth + (leadingWidth > 0 && hasCenter ? spacing : 0)
        let rightEdge = avail - trailingWidth - (trailingWidth > 0 && hasCenter ? spacing : 0)
        let centerSlotWidth = max(0, rightEdge - leftEdge)
        let centerWidth = min(centerIdeal, centerSlotWidth)

        // True geometric center of the full window expressed in content-bounds coordinates.
        let totalWindowWidth = avail + leadingInset + trailingInset
        let idealCenterX = (totalWindowWidth / 2) - leadingInset
        let centeredX = idealCenterX - (centerWidth / 2)
        let centerX = min(max(centeredX, leftEdge), max(leftEdge, rightEdge - centerWidth))

        return Placement(
            leadingX: 0,
            leadingWidth: leadingWidth,
            centerX: centerX,
            centerWidth: centerWidth,
            trailingX: avail - trailingWidth,
            trailingWidth: trailingWidth
        )
    }
}

/// Three-zone horizontal SwiftUI Layout backed by `PCodeTitleBarGeometry`.
private struct PCodeTitleBarLayout: Layout {
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    var spacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let height = sizes.map(\.height).max() ?? 0
        if let proposedWidth = proposal.width {
            return CGSize(width: proposedWidth, height: height)
        }
        let nonEmptyWidths = sizes.map(\.width).filter { $0 > 0 }
        let gaps = CGFloat(max(0, nonEmptyWidths.count - 1)) * spacing
        return CGSize(width: nonEmptyWidths.reduce(0, +) + gaps, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let leading = subviews[0]
        let center = subviews[1]
        let trailing = subviews[2]

        let leadingSize = leading.sizeThatFits(.unspecified)
        let centerSize = center.sizeThatFits(.unspecified)
        let trailingSize = trailing.sizeThatFits(.unspecified)
        let leadingMinWidth = leading.sizeThatFits(.zero).width
        let trailingMinWidth = trailing.sizeThatFits(.zero).width

        let p = PCodeTitleBarGeometry.resolve(
            availableWidth: bounds.width,
            leadingInset: leadingInset,
            trailingInset: trailingInset,
            leadingIdeal: leadingSize.width,
            centerIdeal: centerSize.width,
            trailingIdeal: trailingSize.width,
            leadingMin: leadingMinWidth,
            trailingMin: trailingMinWidth,
            spacing: spacing
        )

        leading.place(
            at: CGPoint(x: bounds.minX + p.leadingX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: p.leadingWidth, height: bounds.height)
        )
        center.place(
            at: CGPoint(x: bounds.minX + p.centerX + p.centerWidth / 2, y: bounds.midY),
            anchor: .center,
            proposal: ProposedViewSize(width: p.centerWidth, height: bounds.height)
        )
        trailing.place(
            at: CGPoint(x: bounds.minX + p.trailingX + p.trailingWidth, y: bounds.midY),
            anchor: .trailing,
            proposal: ProposedViewSize(width: p.trailingWidth, height: bounds.height)
        )
    }
}

/// Tells the main session's transcript when workspace-level surfaces cover its text (an
/// overlay Conductor with its scrim, Peek over the detail area, or full-window modal overlays
/// like the directory picker and Quick Add Task), so it pauses following the bottom. A split
/// Conductor and the Usage card sit beside or above the text and don't.
private struct PCodeDetailCoverage: ViewModifier {
    @ObservedObject var peek: PCodePeekController
    let coveredByPanel: Bool

    func body(content: Content) -> some View {
        content.environment(\.pcodeDetailCovered, coveredByPanel || peek.isShowing)
    }
}

/// Mounts the non-modal right-margin Plan Usage panel inside `detailPane`.
/// Observes the active pane (and its right-hand panel state + typography) and Peek so the
/// panel fits cleanly inside empty right-side padding without stealing focus, blocking
/// hover/clicks on the sidebar or conversation, or colliding with Peek controls.
private struct PCodeUsageCardHost: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var peek: PCodePeekController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let pane: PCodeSessionPane?
    let detailSize: CGSize
    let conductorVisible: Bool

    init(
        workspace: PCodeWorkspace,
        pane: PCodeSessionPane?,
        detailSize: CGSize,
        conductorVisible: Bool
    ) {
        self.workspace = workspace
        self.peek = workspace.peek
        self.pane = pane
        self.detailSize = detailSize
        self.conductorVisible = conductorVisible
    }

    private var showingFullWidthOverlay: Bool {
        workspace.showingBoard
            || (workspace.showingGlobalBrowser && !workspace.isGlobalBrowserPoppedOut)
    }

    /// Yield temporarily while Peek is showing so Peek's header controls and hover tracking
    /// stay unobstructed, without closing the user's pinned Usage panel.
    private var visible: Bool {
        workspace.usagePopoverShown && !peek.isShowing
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if visible {
                Group {
                    if let pane {
                        PCodeActivePaneUsageCard(
                            workspace: workspace,
                            pane: pane,
                            detailSize: detailSize,
                            conductorVisible: conductorVisible,
                            showingFullWidthOverlay: showingFullWidthOverlay
                        )
                    } else {
                        let hasRightPanel = conductorVisible || showingFullWidthOverlay
                        let launcherRightPadding = hasRightPanel ? nil : max(0, (detailSize.width - 600) * 0.5)
                        let placement = PCodeUsagePanelLayout.resolve(
                            detailSize: detailSize,
                            proseRightPadding: launcherRightPadding,
                            hasRightSidePanel: hasRightPanel,
                            hasRightPanelHeader: hasRightPanel
                        )
                        PCodeUsageCard(
                            usageStore: workspace.usageStore,
                            activeModel: "",
                            directory: NSHomeDirectory(),
                            width: placement.width,
                            isDockedInMargin: placement.isDockedInMargin,
                            maxBodyHeight: placement.maxBodyHeight,
                            dismiss: { workspace.usagePopoverShown = false })
                            .padding(.top, placement.topInset)
                            .padding(.trailing, placement.trailingInset)
                    }
                }
                .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .allowsHitTesting(visible)
        .animation(
            PCodeMotion.panel(reduceMotion: reduceMotion),
            value: visible
        )
    }
}

private struct PCodeActivePaneUsageCard: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var inspectorState: PCodeInspectorState
    @ObservedObject var btwDrawer: PCodeDrawer
    @ObservedObject private var typography = PCodeTypography.shared
    let detailSize: CGSize
    let conductorVisible: Bool
    let showingFullWidthOverlay: Bool

    init(
        workspace: PCodeWorkspace,
        pane: PCodeSessionPane,
        detailSize: CGSize,
        conductorVisible: Bool,
        showingFullWidthOverlay: Bool
    ) {
        self.workspace = workspace
        self.pane = pane
        self.inspectorState = pane.inspectorState
        self.btwDrawer = pane.composer?.btwDrawer ?? pane.surface?.pcodeDrawer ?? PCodeDrawer.empty
        self.detailSize = detailSize
        self.conductorVisible = conductorVisible
        self.showingFullWidthOverlay = showingFullWidthOverlay
    }

    private var placement: PCodeUsagePanelLayout.Placement {
        let inspectorOpen = inspectorState.isOpen && !conductorVisible
        let btwOpen = (pane.composer != nil || pane.surface != nil) && btwDrawer.isOpen && !conductorVisible
        let hasRightPanel = conductorVisible || showingFullWidthOverlay || inspectorOpen || btwOpen
        let proseRightPadding: CGFloat?
        if !hasRightPanel && pane.surface == nil {
            let column = PCodeTranscriptDocumentView.columnMetrics(
                forAvailableWidth: detailSize.width,
                typography: typography.snapshot
            )
            proseRightPadding = max(0, detailSize.width - (column.originX + column.proseWidth))
        } else {
            proseRightPadding = nil
        }
        return PCodeUsagePanelLayout.resolve(
            detailSize: detailSize,
            proseRightPadding: proseRightPadding,
            hasRightSidePanel: hasRightPanel,
            hasRightPanelHeader: hasRightPanel
        )
    }

    var body: some View {
        let layout = placement
        PCodeUsageCard(
            usageStore: workspace.usageStore,
            activeModel: pane.modelName,
            directory: pane.projectPath,
            width: layout.width,
            isDockedInMargin: layout.isDockedInMargin,
            maxBodyHeight: layout.maxBodyHeight,
            dismiss: { workspace.usagePopoverShown = false })
            .padding(.top, layout.topInset)
            .padding(.trailing, layout.trailingInset)
    }
}

/// Title bar content when no session pane is selected: keeps `"pcode"` geometrically
/// centered while still showing and refreshing recent providers' usage on the right.
private struct PCodeEmptyTitleContent: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var usageStore: PCodeUsageStore
    @Environment(\.controlActiveState) private var controlActiveState
    let leadingClearance: CGFloat
    let trailingClearance: CGFloat

    @State private var usageClock = Date()
    private static let usageRefreshTimer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    var body: some View {
        PCodeTitleBarLayout(
            leadingInset: leadingClearance,
            trailingInset: trailingClearance,
            spacing: 12
        ) {
            Color.clear.frame(width: 0, height: 1)
                .allowsHitTesting(false)
            Text("pcode")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .allowsHitTesting(false)
            PCodeTitleBarUsageButton(
                usageStore: usageStore,
                activeModel: "",
                clock: usageClock,
                isPopoverPresented: $workspace.usagePopoverShown)
        }
        .padding(.leading, leadingClearance)
        .padding(.trailing, trailingClearance)
        .onAppear {
            workspace.window?.title = "pcode"
            usageClock = Date()
            usageStore.refreshRecentIfNeeded(activeModel: "", directory: NSHomeDirectory())
        }
        .onChange(of: controlActiveState) { state in
            if state != .inactive {
                usageClock = Date()
                usageStore.refreshRecentIfNeeded(activeModel: "", directory: NSHomeDirectory())
            }
        }
        .onReceive(usageStore.$usageByProvider) { _ in
            usageClock = Date()
        }
        .onReceive(Self.usageRefreshTimer) { _ in
            guard workspace.windowVisible() else { return }
            usageClock = Date()
            usageStore.refreshRecentIfNeeded(activeModel: "", directory: NSHomeDirectory())
        }
    }
}

/// Observes the active pane directly so title (`/rename`, auto-title) and activity
/// changes refresh the title bar without re-rendering the whole workspace.
private struct PCodeActiveSessionTitleContent: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var usageStore: PCodeUsageStore
    @Environment(\.controlActiveState) private var controlActiveState
    let leadingClearance: CGFloat
    let trailingClearance: CGFloat

    @State private var wasRunning = false
    @State private var usageClock = Date()

    private static let usageRefreshTimer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    private var savedInfo: PCodeSessionInfo? {
        workspace.info(for: pane)
    }

    private var title: String {
        workspace.displayTitle(for: pane)
    }

    private var projectName: String {
        workspace.projectName(for: pane)
    }

    private var worktreeName: String? {
        savedInfo?.worktreeName ?? pane.worktreeName
    }

    private var modelParts: (provider: String?, name: String) {
        PCodeSessionMetadataDisplay.splitModel(pane.modelName)
    }

    private var effortLabel: String? {
        PCodeSessionMetadataDisplay.normalizedEffort(pane.modelEffort)
    }

    private var contextRatio: Double? {
        PCodeSessionMetadataDisplay.contextFillRatio(pane.contextUsage)
    }

    private var contextAccentColor: Color {
        guard let ratio = contextRatio else { return .secondary }
        if ratio >= 0.90 { return .red.opacity(0.9) }
        if ratio >= 0.75 { return .orange.opacity(0.9) }
        return .secondary
    }

    private var usesNativeComposer: Bool { pane.composer != nil }
    private var hasContext: Bool { !pane.contextUsage.isEmpty }
    private var showTitlebarModel: Bool { !usesNativeComposer && !modelParts.name.isEmpty }
    private var showTitlebarContext: Bool { !usesNativeComposer && hasContext }

    private var projectPill: some View {
        HStack(spacing: 4.5) {
            Text(projectName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.tail)
            if let worktreeName, !worktreeName.isEmpty {
                Text("/")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                Text(worktreeName)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.72))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 4)
        .allowsHitTesting(false)
    }

    private var titleCluster: some View {
        let resolution = workspace.statusResolution(for: .pane(pane))
        return HStack(spacing: 7) {
            if resolution.activity != .idle {
                PCodeActivityIndicator(
                    activity: resolution.activity,
                    failureHelp: resolution.failureReason,
                    attention: resolution.attention
                )
                .frame(width: 10, height: 10)
            }

            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .allowsHitTesting(false)
    }

    private var trailingCluster: some View {
        HStack(spacing: 6) {
            PCodeSessionChangeStatsChip(changesStore: pane.changesStore) {
                workspace.openInspectorChanges(in: pane)
            }

            if showTitlebarModel {
                let isRateLimitFallback = !pane.rateLimitFallbackFrom.isEmpty
                let activeTeam = pane.team
                HStack(spacing: 4) {
                    if isRateLimitFallback {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color.orange.opacity(0.9))
                    }
                    if activeTeam != nil {
                        Image(systemName: "person.2")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.secondary.opacity(0.75))
                    } else if let provider = modelParts.provider {
                        Text(provider)
                            .font(.system(size: 10.5, weight: .regular))
                            .foregroundStyle(.secondary.opacity(0.65))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Text(modelParts.name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                    if let activeTeam {
                        Text("→")
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(.secondary.opacity(0.55))
                        Text(activeTeam.shortWorker)
                            .font(.system(size: 10.5, weight: .regular))
                            .foregroundStyle(.secondary.opacity(0.85))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if let effortLabel {
                        Text("(\(effortLabel))")
                            .font(.system(size: 10.5, weight: .regular))
                            .foregroundStyle(.secondary.opacity(0.65))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(
                    Capsule(style: .continuous)
                        .fill(isRateLimitFallback ? Color.orange.opacity(0.10) : Color.primary.opacity(0.06))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            isRateLimitFallback ? Color.orange.opacity(0.58) : Color.clear,
                            lineWidth: isRateLimitFallback ? 0.85 : 0
                        )
                )
                .help(
                    isRateLimitFallback
                        ? (activeTeam.map {
                            "Team \($0.spec) (\($0.lead) → \($0.worker)) — switched from \(pane.rateLimitFallbackFrom) due to rate limit"
                        } ?? "Switched from \(pane.rateLimitFallbackFrom) due to rate limit")
                        : (activeTeam.map { "Team \($0.spec): \($0.lead) → \($0.worker)" } ?? pane.modelName)
                )
                .allowsHitTesting(isRateLimitFallback || activeTeam != nil)
            }

            if showTitlebarContext {
                HStack(spacing: 5) {
                    if let ratio = contextRatio {
                        let barWidth: CGFloat = 24
                        let fillWidth: CGFloat = ratio > 0 ? max(2, barWidth * ratio) : 0
                        ZStack(alignment: .leading) {
                            Capsule(style: .continuous)
                                .fill(Color.primary.opacity(0.10))
                            if fillWidth > 0 {
                                Capsule(style: .continuous)
                                    .fill(contextAccentColor.opacity(0.8))
                                    .frame(width: fillWidth)
                            }
                        }
                        .frame(width: barWidth, height: 3.5)
                    }
                    Text(pane.contextUsage)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(contextAccentColor)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
                .allowsHitTesting(false)
            }

            PCodeTitleBarUsageButton(
                usageStore: usageStore,
                activeModel: pane.modelName,
                clock: usageClock,
                isPopoverPresented: $workspace.usagePopoverShown)
                .layoutPriority(1)
        }
    }

    var body: some View {
        PCodeTitleBarLayout(
            leadingInset: leadingClearance,
            trailingInset: trailingClearance,
            spacing: 12
        ) {
            projectPill.clipped()
            titleCluster.clipped()
            trailingCluster.clipped()
        }
        .padding(.leading, leadingClearance)
        .padding(.trailing, trailingClearance)
        .onAppear {
            syncWindowTitle()
            wasRunning = pane.activity == .running
            usageClock = Date()
            usageStore.refreshRecentIfNeeded(activeModel: pane.modelName, directory: pane.projectPath)
        }
        .onChange(of: title) { _ in syncWindowTitle() }
        .onChange(of: projectName) { _ in syncWindowTitle() }
        .onChange(of: pane.modelName) { model in
            usageClock = Date()
            usageStore.refreshRecentIfNeeded(activeModel: model, directory: pane.projectPath)
        }
        .onChange(of: pane.activity) { activity in
            if wasRunning, activity != .running {
                usageClock = Date()
                usageStore.refreshRecentIfNeeded(
                    activeModel: pane.modelName,
                    directory: pane.projectPath)
            }
            wasRunning = activity == .running
        }
        .onChange(of: controlActiveState) { state in
            if state != .inactive {
                usageClock = Date()
                usageStore.refreshRecentIfNeeded(activeModel: pane.modelName, directory: pane.projectPath)
            }
        }
        .onReceive(usageStore.$usageByProvider) { _ in
            usageClock = Date()
        }
        .onReceive(Self.usageRefreshTimer) { _ in
            guard workspace.windowVisible() else { return }
            usageClock = Date()
            usageStore.refreshRecentIfNeeded(activeModel: pane.modelName, directory: pane.projectPath)
        }
    }

    private func syncWindowTitle() {
        let full = "\(projectName) — \(title)"
        if workspace.window?.title != full {
            workspace.window?.title = full
        }
    }
}

/// The one workspace window.
final class PCodeWorkspaceController: NSWindowController, NSWindowDelegate {
    private static var instance: PCodeWorkspaceController?
    let workspace: PCodeWorkspace

    /// The controller, if the window was ever made.
    static var existing: PCodeWorkspaceController? { instance }

    static func shared(_ ghostty: Ghostty.App) -> PCodeWorkspaceController {
        if let instance { return instance }
        let controller = PCodeWorkspaceController(ghostty: ghostty)
        instance = controller
        return controller
    }

    /// Show the window, restoring sessions once on first open.
    static func show(_ ghostty: Ghostty.App) {
        PCodeStartupTrace.mark("show workspace", once: true)
        // First show: start the login shell now, beside building the window.
        if instance == nil { PCodeWorkspaceMode.warmLoginShellCache() }
        let controller = shared(ghostty)
        MainActor.assumeIsolated {
            controller.workspace.browserRegistry.start(workspace: controller.workspace)
        }
        if !controller.workspace.hasRestored {
            controller.workspace.restore()
        } else if controller.workspace.panes.isEmpty && !controller.workspace.showingDirectoryPicker {
            controller.workspace.reloadHistory()
            controller.workspace.launcherFocusTrigger += 1
        }
        // A harness launch (scripts/gdbg.py) is driven over the debug socket and
        // must never pull focus from, or cover, the app the user is working in.
        // If the user activates the app themselves later, show it normally.
        if ProcessInfo.processInfo.environment["PCODE_BACKGROUND_LAUNCH"] != nil && !NSApp.isActive {
            controller.window?.orderBack(nil)
        } else {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        PCodeStartupTrace.mark("window shown", once: true)
    }

    private init(ghostty: Ghostty.App) {
        workspace = PCodeWorkspace(ghostty: ghostty)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "pcode"
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        // Opaque, in the terminal's own color, as Ghostty's windows are: the
        // window server then never blends anything under the terminal.
        window.titlebarAppearsTransparent = true
        window.isOpaque = true
        window.backgroundColor = NSColor(ghostty.config.backgroundColor).withAlphaComponent(1)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        // Keep mouseMoved events flowing even when no terminal SurfaceView is open so auto-hide reveal still works.
        window.acceptsMouseMovedEvents = true
        let hosting = NSHostingController(
            rootView: PCodeWindowVisibilityReader(
                visibility: workspace.windowVisibility,
                content: PCodeWorkspaceView(workspace: workspace)
                    .frame(minWidth: 700, minHeight: 400)
                    .environmentObject(ghostty)))
        // The window keeps its own size; by default the controller shrinks it
        // to SwiftUI's ideal size, which for a split view is tiny.
        hosting.sizingOptions = [.minSize]
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 1200, height: 800))
        window.setFrameAutosaveName("PCodeWorkspace")
        if !window.setFrameUsingName("PCodeWorkspace") || window.frame.width < 700 {
            window.setContentSize(NSSize(width: 1200, height: 800))
            window.center()
        }
        super.init(window: window)
        window.delegate = self
        workspace.window = window
        PCodeInspectorState.workspaceWindow = window
        lastWindowWasCompact = PCodeInspectorState.isCompactWindow(width: window.frame.width)
        syncTitlebarMetrics(for: window)
        workspace.followAppearance()
        workspace.windowVisible = { [weak window] in
            window?.occlusionState.contains(.visible) ?? false
        }
        let activityMonitor = PCodeWindowActivityMonitor.forWindow(window)
        windowActivityMonitor = activityMonitor
        windowActivityToken = activityMonitor.addObserver(owner: self) { [weak self] _ in
            self?.workspace.syncOcclusion()
        }
        // A light/dark switch (`theme = light:…,dark:…`) reloads the config;
        // the titlebar and any gap must take the new background too.
        configSubscription = ghostty.$config
            .receive(on: DispatchQueue.main)
            .sink { [weak window] config in
                window?.backgroundColor = NSColor(config.backgroundColor).withAlphaComponent(1)
            }
        // Intercept ⌘+/⌘=/⌘-/⌘0 at window level before any focused Ghostty SurfaceView
        // can handle it as a single-surface terminal binding, so transcript, diff view,
        // editor, and shell drawer always scale together regardless of focus.
        fontSizeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            // Route New Tab before the workspace's New Task equivalent or a web
            // content responder can consume it. Leave ⇧⌘T and other windows alone.
            if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
               event.charactersIgnoringModifiers?.lowercased() == "t",
               !self.workspace.showingQuickAddTask, !self.workspace.showingDirectoryPicker,
               self.window?.attachedSheet == nil {
                let handled = MainActor.assumeIsolated {
                    if self.workspace.isGlobalBrowserFullWidth {
                        self.workspace.showBrowserPalette()
                        return true
                    }
                    guard !self.workspace.showingBoard, let pane = self.workspace.selectedPane,
                          pane.inspectorState.isOpen, pane.inspectorState.activeTab == .browser else { return false }
                    self.workspace.newContextualBrowserTab(beside: pane)
                    return true
                }
                if handled { return nil }
            }
            // Bare Escape closes the topmost popup wherever the keyboard is, unless
            // what has the keyboard handles Escape itself.
            if event.keyCode == 53,
               event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
               (self.window?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true {
                let dismissed = MainActor.assumeIsolated {
                    !self.workspace.escapeHandledByFocusedPopup(in: self.window)
                        && self.workspace.dismissTopmostPopup()
                }
                if dismissed { return nil }
            }
            // While the Browser has the keyboard, ⌘+/⌘-/⌘0 zoom the page and the Browser's
            // own shortcuts (⇧⌘T, ⇧⌘C, ⌘1–9, ⌘F) act; anywhere else they pass on.
            if MainActor.assumeIsolated({ self.workspace.handleBrowserShortcut(event) }) { return nil }
            guard let action = PCodeFontSizeShortcut.match(event) else { return event }
            switch action {
            case .increase: self.increaseFontSize(self)
            case .decrease: self.decreaseFontSize(self)
            case .reset: self.resetFontSize(self)
            }
            return nil
        }
    }

    private var configSubscription: AnyCancellable?
    private var fontSizeKeyMonitor: Any?
    private weak var windowActivityMonitor: PCodeWindowActivityMonitor?
    private var windowActivityToken: UUID?
    /// The inspector size class at the last resize (`windowDidResize`).
    private var lastWindowWasCompact: Bool?

    deinit {
        if let fontSizeKeyMonitor {
            NSEvent.removeMonitor(fontSizeKeyMonitor)
        }
        let m = windowActivityMonitor
        let t = windowActivityToken
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if let m, let t { m.removeObserver(t) }
            }
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        workspace.syncOcclusion()
        if workspace.windowVisible() {
            workspace.selectedMaybeSeen()
        } else {
            workspace.windowStoppedViewing()
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        workspace.selectedMaybeSeen()
    }

    /// Resizing across `PCodeInspectorState.openByDefaultMinWindowWidth` opens or closes
    /// every session's inspector by the same rule a new session starts with.
    /// A drag waits for `windowDidEndLiveResize`, so wobbling across the threshold
    /// doesn't flap the panel and reflow the transcript mid-drag.
    func windowDidResize(_ notification: Notification) {
        guard window?.inLiveResize != true else { return }
        applyInspectorSizeClass()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        applyInspectorSizeClass()
    }

    private func applyInspectorSizeClass() {
        guard let width = window?.frame.width else { return }
        let compact = PCodeInspectorState.isCompactWindow(width: width)
        defer { lastWindowWasCompact = compact }
        guard let last = lastWindowWasCompact, last != compact else { return }
        for pane in workspace.panes {
            pane.inspectorState.windowSizeClassChanged(windowWidth: width)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        workspace.windowStoppedViewing()
        workspace.peek.windowDidResignKey()
        workspace.sidebarWindowDidResignKey()
    }

    func windowWillClose(_ notification: Notification) {
        if workspace.usagePopoverShown {
            workspace.usagePopoverShown = false
        }
        if workspace.showingDirectoryPicker {
            workspace.showingDirectoryPicker = false
        }
        workspace.peek.dismiss(restoreFocus: false)
        MainActor.assumeIsolated {
            workspace.browserRegistry.stop()
            workspace.browserFocusStore = nil
            // The controller can reopen with these same panes. Their RPC handlers
            // live until pane retirement; teardown clears tab grants and waiters.
            for pane in workspace.panes {
                pane.browserStore.teardown()
            }
            workspace.teardownGlobalBrowser()
            workspace.browserAssistant.shutdown()
            workspace.teardownConductor()
        }
        workspace.sidebarWindowWillClose()
    }

    private func syncTitlebarMetrics(for window: NSWindow) {
        let barHeight = window.frame.height - window.contentLayoutRect.height
        if barHeight > 0 {
            workspace.titlebarHeight = barHeight
        }
        if let zoom = window.standardWindowButton(.zoomButton) {
            let maxX = zoom.convert(zoom.bounds, to: nil).maxX
            if maxX > 0 {
                workspace.trafficLightClearance = max(78, ceil(maxX) + 14)
            }
        }
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        workspace.isFullScreen = true
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        workspace.isFullScreen = false
        syncTitlebarMetrics(for: window)
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        workspace.isFullScreen = false
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        workspace.isFullScreen = false
        if let window {
            syncTitlebarMetrics(for: window)
        }
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        workspace.isFullScreen = true
    }

    required init?(coder: NSCoder) { fatalError("not restorable from a coder") }

    // MARK: First Responder

    /// ⌘W: a picker or popup with the keyboard closes itself; otherwise the
    /// focused shell, or the session (the docked editor stands for its session).
    @IBAction func close(_ sender: Any) {
        if PCodeWorkspacePreview.dismissActive(in: window) { return }
        if let picker = PCode.keyboardPicker(in: window) {
            picker.cancel()
            return
        }
        if let overlay = PCode.keyboardOverlay(in: window)?.surface {
            workspace.ghostty.requestClose(surface: overlay)
            return
        }
        if MainActor.assumeIsolated({ PCodeFloatingCardController.dismissActive(in: window) }) {
            return
        }
        if MainActor.assumeIsolated({ workspace.dismissTopmostPopup() }) {
            return
        }
        if workspace.showingGlobalBrowser && !workspace.isGlobalBrowserPoppedOut {
            MainActor.assumeIsolated {
                workspace.dismissGlobalBrowser()
            }
            return
        }
        let side = workspace.alongsidePane
        let closingSplit = side?.ownsFocus(window?.firstResponder) == true
        guard let pane = closingSplit ? side : workspace.selectedPane else { return }
        if pane.shellVisible, let shell = pane.shell, let surface = shell.surface,
           let responder = window?.firstResponder as? NSView,
           responder === shell || responder.isDescendant(of: shell) {
            workspace.ghostty.requestClose(surface: surface)
            return
        }
        if closingSplit {
            workspace.dismissAlongside()
        } else {
            workspace.requestClose(pane)
        }
    }

    @IBAction func closeWindow(_ sender: Any) {
        window?.performClose(sender)
    }

    @IBAction func increaseFontSize(_ sender: Any) {
        workspace.increaseFontSize()
    }

    @IBAction func decreaseFontSize(_ sender: Any) {
        workspace.decreaseFontSize()
    }

    @IBAction func resetFontSize(_ sender: Any) {
        workspace.resetFontSize()
    }
}
