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
