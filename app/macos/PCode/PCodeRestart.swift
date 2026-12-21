import AppKit
import Darwin

/// Restart Pcode: quit and start the newest build, whose workspace reopens the
/// sessions. Each session already runs in a background pcode host, which keeps
/// running (`beginRestart` stops panes closing hosts) and the relaunched pane
/// reattaches to it.
@MainActor
final class PCodeRestart {
    private static var current: PCodeRestart?
    /// Set once quitting to relaunch, so the quit is not confirmed again.
    static private(set) var terminating = false

    private let workspace: PCodeWorkspace?

    private init(workspace: PCodeWorkspace?) {
        self.workspace = workspace
    }

    /// Ask, then restart. A second request while one is being confirmed does nothing.
    static func begin(workspace: PCodeWorkspace?) {
        guard current == nil else { return }
        let restart = PCodeRestart(workspace: workspace)
        current = restart
        restart.confirm()
    }

    private var sheetWindow: NSWindow? {
        guard let window = workspace?.window, window.isVisible else { return nil }
        return window
    }

    private func confirm() {
        let sessions = workspace?.panes.filter { $0.sessionID != nil }.count ?? 0
        let target = PCodeRelaunch.target()
        let alert = NSAlert()
        alert.messageText = "Restart Pcode?"
        var lines: [String] = []
        if sessions > 0 {
            let noun = sessions == 1 ? "session keeps" : "sessions keep"
            lines.append("\(sessions) pcode \(noun) running in the background, turns included, "
                + "and \(sessions == 1 ? "reopens" : "reopen") when Pcode starts again.")
        }
        lines.append("Shells under sessions, sessions without a turn yet, and any other "
            + "terminal windows close, ending what runs in them.")
        if target.resolvingSymlinksInPath() != Bundle.main.bundleURL.resolvingSymlinksInPath() {
            lines.append("Pcode starts again from the newest build, \(target.lastPathComponent).")
        }
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Cancel")
        let handle: (NSApplication.ModalResponse) -> Void = { [self] response in
            if response == .alertFirstButtonReturn { proceed() } else { Self.current = nil }
        }
        if let window = sheetWindow {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    private func proceed() {
        // From here on, panes whose pcode exits leave the saved list alone.
        workspace?.beginRestart()
        relaunch()
    }

    private func relaunch() {
        guard !Self.terminating else { return }
        Self.terminating = true
        let app = PCodeRelaunch.target()
        if !PCodeRelaunch.openWhenGone(app) {
            let alert = NSAlert()
            alert.messageText = "Couldn't start Pcode again"
            alert.informativeText = "Pcode quits now; open it yourself and the sessions reopen."
            alert.runModal()
        }
        // On the next turn, after the confirm alert has fully closed.
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }
}

/// Recognizing pcode's processes by their command line.
enum PCodeProcess {
    /// Whether `pid`'s command line is pcode: `…/pcode ARGS` (renamed by
    /// `pcode.proctitle`, or a binary), or `…/python3 …/pcode ARGS`.
    static func isPCode(_ pid: pid_t) -> Bool { isPCode(arguments: arguments(pid)) }

    static func isPCode(arguments argv: [String]) -> Bool {
        func named(_ arg: String) -> Bool { (arg as NSString).lastPathComponent == "pcode" }
        guard let first = argv.first else { return false }
        if named(first) { return true }
        guard isPython(first), argv.count > 1 else { return false }
        return named(argv[1]) || (argv[1] == "-m" && argv.count > 2 && argv[2] == "pcode")
    }

    /// Whether `pid` is pcode or one of its background hosts, which run as
    /// `…/python3 -P -m pcode.host ARGS` (older ones without `-P`, which may
    /// still be running).
    static func isPCodeOrHost(_ pid: pid_t) -> Bool { isPCodeOrHost(arguments: arguments(pid)) }

    static func isPCodeOrHost(arguments argv: [String]) -> Bool {
        if isPCode(arguments: argv) { return true }
        guard argv.count > 2, isPython(argv[0]) else { return false }
        // Interpreter flags such as `-P` may come before `-m`.
        let rest = argv.dropFirst().drop { $0 != "-m" && $0.hasPrefix("-") }
        return rest.count > 1 && rest.first == "-m" && rest.dropFirst().first == "pcode.host"
    }

    /// `python3`, `python3.15`, or a framework build's `…/Python.app/Contents/MacOS/Python`
    /// (Homebrew's, which a uv tool install runs hosts on).
    private static func isPython(_ path: String) -> Bool {
        (path as NSString).lastPathComponent.lowercased().hasPrefix("python")
    }

    private static let cachedArgMax: Int = {
        var argmax: Int32 = 0
        var length = MemoryLayout<Int32>.size
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&mib, 2, &argmax, &length, nil, 0) == 0, argmax > 0 else { return 0 }
        return Int(argmax)
    }()

    /// A process's argv, read as `ps` does (KERN_PROCARGS2: argc, the exec
    /// path, NUL padding, then the arguments).
    static func arguments(_ pid: pid_t) -> [String] {
        let maxBytes = cachedArgMax
        guard maxBytes > MemoryLayout<Int32>.size else { return [] }
        // Try a small uninitialized buffer first instead of zero-allocating `KERN_ARGMAX` (1 MiB)
        // on every probe; only fall back to `maxBytes` when a process's env+argv exceeds it.
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        let initialCap = min(maxBytes, 16 * 1024)
        var cap = initialCap
        while true {
            let raw = UnsafeMutableRawBufferPointer.allocate(byteCount: cap, alignment: MemoryLayout<Int32>.alignment)
            defer { raw.deallocate() }
            var size = cap
            if sysctl(&mib, 3, raw.baseAddress, &size, nil, 0) == 0 {
                guard size > MemoryLayout<Int32>.size else { return [] }
                let argc = Int(raw.loadUnaligned(as: Int32.self))
                let bytes = raw.bindMemory(to: UInt8.self)
                var index = MemoryLayout<Int32>.size
                // The exec path, then the padding after it.
                while index < size, bytes[index] != 0 { index += 1 }
                while index < size, bytes[index] == 0 { index += 1 }
                var argv: [String] = []
                var lastArgTerminated = true
                while argv.count < argc, index < size {
                    let start = index
                    while index < size, bytes[index] != 0 { index += 1 }
                    if index >= size {
                        lastArgTerminated = false
                        break
                    }
                    argv.append(String(decoding: bytes[start..<index], as: UTF8.self))
                    index += 1
                }
                // On macOS/XNU, `sysctl(KERN_PROCARGS2)` returns 0 with `size == cap` and
                // silently truncates instead of failing with `ENOMEM`. Retry at `maxBytes`
                // whenever the full NUL-terminated argv did not fit inside `cap`.
                if (argv.count < argc || !lastArgTerminated) && size == cap && cap < maxBytes {
                    cap = maxBytes
                    continue
                }
                if !lastArgTerminated, argv.count < argc, index == size {
                    // Best-effort if even `maxBytes` ended mid-argument.
                    return argv
                }
                return argv
            }
            if errno == ENOMEM && cap < maxBytes {
                cap = maxBytes
                continue
            }
            return []
        }
    }
}

/// Starting the newest build once this process has exited.
enum PCodeRelaunch {
    /// The build to start: `builds/current` beside the running bundle, as
    /// pcode's `make app` leaves it, when that is this same app (by
    /// bundle identifier: every install repoints `current`, whatever its
    /// `APP_NAME`, so it may be some test build); else the newest bundle of
    /// this app beside it; else the running bundle (an install elsewhere,
    /// such as Homebrew's in /Applications).
    static func target(running: URL = Bundle.main.bundleURL) -> URL {
        let directory = running.deletingLastPathComponent()
        let current = directory.appendingPathComponent("current")
        guard FileManager.default.fileExists(atPath: current.path),
              let identifier = bundleIdentifier(running) else { return running }
        let resolved = current.resolvingSymlinksInPath()
        if bundleIdentifier(resolved) == identifier { return resolved }
        let siblings = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles])) ?? []
        func created(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
        }
        let builds = siblings.filter { $0.pathExtension == "app" && bundleIdentifier($0) == identifier }
        return builds.max { created($0) < created($1) } ?? running
    }

    /// Read from the bundle's Info.plist, not `Bundle(url:)`, which caches
    /// by path and so can describe an earlier install at the same path.
    private static func bundleIdentifier(_ app: URL) -> String? {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard FileManager.default.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/ghostty").path),
              let info = NSDictionary(contentsOf: plist) else { return nil }
        return info["CFBundleIdentifier"] as? String
    }

    /// What the relaunched app needs from this one's environment: `open`
    /// starts it with launchd's, not ours. Unset ones stay unset.
    private static let forwarded = [
        "GHOSTTY_DEBUG_SOCKET", "PCODE_COMMAND", "PCODE_WORKSPACE", "PCODE_SESSION_DIR",
        "PCODE_HOST_DIR", "XDG_STATE_HOME", "XDG_CONFIG_HOME", "PCODE_BACKGROUND_LAUNCH",
    ]

    /// Start a detached helper that waits for this process to exit, then
    /// opens `app`. In its own session, with no inherited descriptors (a pty
    /// held open would keep a terminal's process from seeing it close).
    /// Should opening `app` by path fail (an install that replaced it as
    /// this one quit), the app is opened by bundle identifier instead.
    static func openWhenGone(_ app: URL) -> Bool {
        let script = #"""
            pid=$1 app=$2 id=$3; shift 3
            while kill -0 "$pid" 2>/dev/null; do sleep 0.1; done
            /usr/bin/open -n "$@" "$app" && exit 0
            [ -n "$id" ] && exec /usr/bin/open -n "$@" -b "$id"
            exit 1
            """#
        let identifier = bundleIdentifier(app) ?? Bundle.main.bundleIdentifier ?? ""
        var args = ["/bin/sh", "-c", script, "sh", String(getpid()), app.path, identifier]
        let environment = ProcessInfo.processInfo.environment
        for key in forwarded {
            if let value = environment[key], !value.isEmpty { args += ["--env", "\(key)=\(value)"] }
        }
        // A harness-launched test app restarts behind the user's apps too.
        if let value = environment["PCODE_BACKGROUND_LAUNCH"], !value.isEmpty { args.append("-g") }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(
            POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGHUP, SIGINT, SIGQUIT, SIGTERM, SIGPIPE, SIGCHLD, SIGUSR1, SIGUSR2] {
            sigaddset(&defaults, signal)
        }
        posix_spawnattr_setsigdefault(&attributes, &defaults)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd: Int32 in 0...2 {
            posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
        }

        let argv = args.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid = pid_t()
        let status = posix_spawn(&pid, "/bin/sh", &actions, &attributes, argv, environ)
        if status != 0 {
            Ghostty.logger.warning("restart: could not start the relaunch helper: \(status)")
        }
        return status == 0
    }
}
