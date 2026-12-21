import AppKit
import Combine
import Darwin
import Foundation

/// Dedicated owner-only Unix socket that lets local CLI commands (`pcode open-url`,
/// `$BROWSER`, and the `open` PATH shim) open `http://`/`https://` URLs in Pcode Browser
/// using the calling session's profile and matching space.
///
/// Kept separate from `DebugSocket` (`Settings > Model Access`) because it only accepts
/// opening web URLs as user tabs (never reading tabs, injecting input, or granting agent
/// access to the opened tab). Listens only while Settings > Browser > Open Links In is
/// set to Pcode Browser.
final class PCodeOpenURLServer {
    struct Request: Equatable {
        let url: URL
        let cwd: String?
        let projectPath: String?
        let profileID: UUID?
        let profileName: String?
        let hostID: String?
        let paneID: UUID?
        let fromShim: Bool
        /// macOS handed the link to Pcode as the default browser
        /// (`PCodeSystemURLHandler`). Opens even when Open Links In is the
        /// system browser: that's Pcode, so declining would only loop it back.
        let fromSystem: Bool
        let checkOnly: Bool

        /// A shell always supplies its cwd. Only a known project (or an explicit
        /// --project) should navigate away from the current Space.
        func destinationProject(history: [PCodeSessionInfo], projects: [String]) -> String? {
            guard let path = projectPath ?? cwd, !path.isEmpty else { return nil }
            let normalized = PCodeWorkspace.normalizePath(path)
            if let session = history.first(where: { PCodeWorkspace.normalizePath($0.workspace) == normalized }) {
                return session.normalizedProjectPath
            }
            if projectPath != nil { return normalized }
            return projects.filter { normalized == $0 || normalized.hasPrefix($0 + "/") }
                .max { $0.count < $1.count }
        }

        init(
            url: URL,
            cwd: String? = nil,
            projectPath: String? = nil,
            profileID: UUID? = nil,
            profileName: String? = nil,
            hostID: String? = nil,
            paneID: UUID? = nil,
            fromShim: Bool = false,
            fromSystem: Bool = false,
            checkOnly: Bool = false
        ) {
            self.url = url
            self.cwd = cwd
            self.projectPath = projectPath
            self.profileID = profileID
            self.profileName = profileName
            self.hostID = hostID
            self.paneID = paneID
            self.fromShim = fromShim
            self.fromSystem = fromSystem
            self.checkOnly = checkOnly
        }
    }

    struct Response: Equatable {
        let ok: Bool
        let fallback: Bool
        let error: String?
        let profile: String?
        let space: String?

        init(
            ok: Bool,
            fallback: Bool = false,
            error: String? = nil,
            profile: String? = nil,
            space: String? = nil
        ) {
            self.ok = ok
            self.fallback = fallback
            self.error = error
            self.profile = profile
            self.space = space
        }

        func jsonData() -> Data {
            var obj: [String: Any] = ["ok": ok]
            if fallback { obj["fallback"] = true }
            if let error, !error.isEmpty { obj["error"] = error }
            if let profile, !profile.isEmpty { obj["profile"] = profile }
            if let space, !space.isEmpty { obj["space"] = space }
            guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else {
                return Data("{\"ok\":false}\n".utf8)
            }
            var out = data
            out.append(0x0A)
            return out
        }
    }

    struct ShimPaths: Equatable {
        let helperPath: String
        let shimDir: String
        let openShimPath: String
    }

    static let shared = PCodeOpenURLServer()
    static let productionBundleID = "com.pcode.terminal"
    static let maxRequestLineBytes = 64 * 1024

    private static let acceptQueue = DispatchQueue(label: "pcode.open-url-socket")
    private let stateLock = NSLock()
    private var source: DispatchSourceRead?
    private var boundFile: (dev: dev_t, ino: ino_t)?
    private var activePath: String?
    private var handler: (@MainActor (Request) -> Response)?
    private var activeClients = Set<Int32>()
    private var settingsCancellable: AnyCancellable?
    private var terminateObserver: NSObjectProtocol?

    deinit {
        stop()
        if let observer = terminateObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var socketPath: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activePath
    }

    // MARK: - Paths & Shims

    static func stateDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let state = environment["XDG_STATE_HOME"].flatMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let expanded = (trimmed as NSString).expandingTildeInPath
            return expanded.hasPrefix("/") ? expanded : nil
        } ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        return (state as NSString).appendingPathComponent("pcode")
    }

    /// A filename-safe tag for a non-production bundle ID (`com.pcode.terminal.dev`
    /// gives `dev`), or nil for the real app. Per-app sockets use it so a second
    /// install never takes over the real Pcode.app's.
    static func sanitizedBundleSuffix(_ bundleIdentifier: String?) -> String? {
        guard let raw = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw != productionBundleID
        else { return nil }
        let stripped = raw.hasPrefix(productionBundleID + ".")
            ? String(raw.dropFirst(productionBundleID.count + 1))
            : raw
        let safe = stripped.map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")) ? ch : "_"
        }
        let result = String(safe)
        return result.isEmpty ? nil : String(result.prefix(32))
    }

    static func defaultSocketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> String {
        if let explicit = environment["PCODE_OPEN_URL_SOCKET"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return (explicit as NSString).expandingTildeInPath
        }
        let dir = stateDirectory(environment: environment)
        if let suffix = sanitizedBundleSuffix(bundleIdentifier) {
            return (dir as NSString).appendingPathComponent("open-url-\(suffix).sock")
        }
        return (dir as NSString).appendingPathComponent("open-url.sock")
    }

    static func shimPaths(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> ShimPaths {
        let base = stateDirectory(environment: environment)
        let root: String
        if let suffix = sanitizedBundleSuffix(bundleIdentifier) {
            root = (base as NSString).appendingPathComponent("open-url-\(suffix)")
        } else {
            root = base
        }
        let binDir = (root as NSString).appendingPathComponent("bin")
        let shimDir = (root as NSString).appendingPathComponent("shims")
        return ShimPaths(
            helperPath: (binDir as NSString).appendingPathComponent("pcode-browser"),
            shimDir: shimDir,
            openShimPath: (shimDir as NSString).appendingPathComponent("open")
        )
    }

    static let browserHelperScript = """
        #!/bin/sh
        # Pcode $BROWSER helper: routes http(s):// URLs to Pcode Browser when enabled,
        # falling back cleanly to macOS /usr/bin/open.
        if [ "$#" -lt 1 ]; then
          exit 0
        fi
        url="$1"
        case "$url" in
          [hH][tT][tT][pP]://?* | [hH][tT][tT][pP][sS]://?*)
            ;;
          *)
            exec /usr/bin/open "$@"
            ;;
        esac
        pcode_bin="${PCODE_OPEN_URL_BIN:-}"
        if [ -z "$pcode_bin" ] || [ ! -f "$pcode_bin" ] || [ ! -x "$pcode_bin" ]; then
          pcode_bin=$(command -v pcode 2>/dev/null || true)
        fi
        if [ -n "$pcode_bin" ] && [ -f "$pcode_bin" ] && [ -x "$pcode_bin" ]; then
          "$pcode_bin" open-url --from-shim "$url" && exit 0
        fi
        exec /usr/bin/open "$url"
        """ + "\n"

    static let openShimScript = """
        #!/bin/sh
        # Pcode PATH shim for macOS `open`: intercepts bare http(s):// URLs (no flags)
        # and forwards them to a user-configured $BROWSER or Pcode Browser. Everything
        # else (files, folders, -a/-b/other flags, non-web schemes) runs /usr/bin/open.
        if [ "$#" -eq 1 ]; then
          url="$1"
        elif [ "$#" -eq 2 ] && [ "$1" = "--" ]; then
          url="$2"
        else
          exec /usr/bin/open "$@"
        fi
        case "$url" in
          [hH][tT][tT][pP]://?* | [hH][tT][tT][pP][sS]://?*)
            ;;
          *)
            exec /usr/bin/open "$@"
            ;;
        esac
        if [ "${PCODE_OPEN_SHIM_IN_FLIGHT:-}" = "1" ]; then
          exec /usr/bin/open "$@"
        fi
        export PCODE_OPEN_SHIM_IN_FLIGHT=1
        pcode_bin="${PCODE_OPEN_URL_BIN:-}"
        if [ -z "$pcode_bin" ] || [ ! -f "$pcode_bin" ] || [ ! -x "$pcode_bin" ]; then
          pcode_bin=$(command -v pcode 2>/dev/null || true)
        fi
        if [ -n "$pcode_bin" ] && [ -f "$pcode_bin" ] && [ -x "$pcode_bin" ]; then
          "$pcode_bin" open-url --from-open-shim "$url" && exit 0
        fi
        exec /usr/bin/open "$@"
        """ + "\n"

    @discardableResult
    static func ensureShimsInstalled(paths: ShimPaths = shimPaths()) -> Bool {
        let ok1 = writeExecutableScript(browserHelperScript, to: paths.helperPath)
        let ok2 = writeExecutableScript(openShimScript, to: paths.openShimPath)
        return ok1 && ok2
    }

    private static func writeExecutableScript(_ content: String, to path: String) -> Bool {
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        do {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return false
        }
        let targetData = Data(content.utf8)
        if let existing = fm.contents(atPath: path), existing == targetData {
            var info = stat()
            if lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, (info.st_mode & 0o777) == 0o700 {
                return true
            }
        }
        let tmpPath = (dir as NSString).appendingPathComponent(".\((path as NSString).lastPathComponent).tmp.\(UUID().uuidString)")
        let fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o700)
        guard fd >= 0 else { return false }
        let written = writeAll(targetData, to: fd)
        let closed = close(fd) == 0
        guard written && closed else {
            unlink(tmpPath)
            return false
        }
        guard rename(tmpPath, path) == 0 else {
            unlink(tmpPath)
            return false
        }
        return true
    }

    /// Environment variables to merge into a spawned terminal, shell drawer, or session host.
    ///
    /// Context variables (`PCODE_OPEN_URL_SOCKET`, `PCODE_PROJECT_PATH`, `PCODE_PANE_ID`) are
    /// always populated when the socket is active so explicit `pcode open-url` works even if
    /// automatic terminal routing is off. `$BROWSER` and `PCODE_OPEN_SHIM_DIR` (plus `PATH`
    /// prepending when `prependPath` is true) are added only when `enableShims` is true.
    static func terminalEnvironment(
        projectPath: String?,
        profileID: UUID? = nil,
        profileName: String? = nil,
        paneID: UUID? = nil,
        hostID: String? = nil,
        socketPath: String?,
        enableShims: Bool,
        pcodeBinaryPath: String? = nil,
        existingEnv: [String: String] = [:],
        prependPath: Bool = true,
        shims: ShimPaths = shimPaths()
    ) -> [String: String] {
        var env: [String: String] = [:]
        if let socketPath, !socketPath.isEmpty {
            env["PCODE_OPEN_URL_SOCKET"] = socketPath
        }
        if let projectPath, !projectPath.isEmpty {
            env["PCODE_PROJECT_PATH"] = projectPath
        }
        if let profileID {
            env["PCODE_PROFILE_ID"] = profileID.uuidString
        }
        if let profileName, !profileName.isEmpty {
            env["PCODE_PROFILE_NAME"] = profileName
        }
        if let paneID {
            env["PCODE_PANE_ID"] = paneID.uuidString
        }
        if let hostID, !hostID.isEmpty {
            env["PCODE_HOST_ID"] = hostID
        }
        guard enableShims else { return env }
        guard ensureShimsInstalled(paths: shims) else { return env }
        env["PCODE_BROWSER_HELPER"] = shims.helperPath
        env["PCODE_OPEN_SHIM_DIR"] = shims.shimDir
        if let pcodeBinaryPath, !pcodeBinaryPath.isEmpty {
            env["PCODE_OPEN_URL_BIN"] = pcodeBinaryPath
        }
        let existingBrowser = existingEnv["BROWSER"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if existingBrowser.isEmpty {
            env["BROWSER"] = shims.helperPath
        }
        if prependPath, let existingPath = existingEnv["PATH"], !existingPath.isEmpty {
            env["PATH"] = Self.prependingDir(shims.shimDir, toPath: existingPath)
        }
        return env
    }

    static func prependingDir(_ dir: String, toPath path: String) -> String {
        let parts = path.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        if parts.first == dir { return path }
        let filtered = parts.filter { $0 != dir }
        return ([dir] + filtered).joined(separator: ":")
    }

    // MARK: - Lifecycle

    /// Observe `PCodeBrowserSettingsStore.shared` so the socket listens only while
    /// Settings > Browser > Open Links In is `.pcode` (skipped under XCTest).
    @MainActor
    func startIfNeeded() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        if terminateObserver == nil {
            terminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.stop()
            }
        }
        if settingsCancellable == nil {
            settingsCancellable = PCodeBrowserSettingsStore.shared.$settings
                .map(\.openLinksIn)
                .removeDuplicates()
                .sink { [weak self] target in
                    self?.syncListening(for: target)
                }
        }
        syncListening(for: PCodeBrowserSettingsStore.shared.openLinksIn)
    }

    @MainActor
    private func syncListening(for target: PCodeBrowserLinkTarget) {
        if target == .pcode {
            guard socketPath == nil else { return }
            let path = Self.defaultSocketPath()
            _ = Self.ensureShimsInstalled()
            if !start(path: path, handler: { Self.handleWorkspaceRequest($0) }) {
                Ghostty.logger.warning("open-url socket: could not listen on \(path, privacy: .public)")
            }
        } else {
            stop()
        }
    }

    @discardableResult
    func start(path: String, handler: @escaping @MainActor (Request) -> Response) -> Bool {
        stop()

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        // Validate sun_path length BEFORE touching the filesystem (lstat/unlink).
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            return false
        }

        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        var info = stat()
        if lstat(path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFSOCK, !Self.isLive(path) else { return false }
            unlink(path)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }

        let oldMask = umask(0o077)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(oldMask)
        guard bound == 0 else {
            close(fd)
            return false
        }
        _ = chmod(path, 0o600)
        var statBuf = stat()
        let fileID: (dev: dev_t, ino: ino_t)? = lstat(path, &statBuf) == 0 ? (statBuf.st_dev, statBuf.st_ino) : nil
        guard listen(fd, 16) == 0 else {
            close(fd)
            unlink(path)
            return false
        }

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: Self.acceptQueue)
        src.setEventHandler { [weak self] in
            self?.acceptClients(on: fd)
        }
        src.setCancelHandler {
            close(fd)
        }

        stateLock.lock()
        source = src
        boundFile = fileID
        activePath = path
        self.handler = handler
        stateLock.unlock()

        src.resume()
        return true
    }

    func stop() {
        stateLock.lock()
        let src = source
        let path = activePath
        let fileID = boundFile
        let clients = activeClients
        source = nil
        boundFile = nil
        activePath = nil
        handler = nil
        stateLock.unlock()

        src?.cancel()
        for fd in clients {
            shutdown(fd, SHUT_RDWR)
        }
        if let path, let fileID {
            var current = stat()
            if lstat(path, &current) == 0, current.st_dev == fileID.dev, current.st_ino == fileID.ino {
                unlink(path)
            }
        }
    }

    // MARK: - Client Handling

    private func acceptClients(on fd: Int32) {
        while true {
            let clientFD = accept(fd, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            // Clear O_NONBLOCK inherited from the listening socket so read/write respect SO_*TIMEO.
            let cflags = fcntl(clientFD, F_GETFL, 0)
            if cflags >= 0, (cflags & O_NONBLOCK) != 0 {
                _ = fcntl(clientFD, F_SETFL, cflags & ~O_NONBLOCK)
            }
            stateLock.lock()
            activeClients.insert(clientFD)
            let callback = handler
            stateLock.unlock()

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer {
                    close(clientFD)
                    if let self {
                        self.stateLock.lock()
                        self.activeClients.remove(clientFD)
                        self.stateLock.unlock()
                    }
                }
                guard let callback else {
                    _ = Self.writeAll(Response(ok: false, fallback: true, error: "server stopped").jsonData(), to: clientFD)
                    return
                }
                Self.serveClient(clientFD, callback: callback)
            }
        }
    }

    private static func serveClient(_ clientFD: Int32, callback: @escaping @MainActor (Request) -> Response) {
        var noSigPipe: Int32 = 1
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(clientFD, &peerUID, &peerGID) == 0, peerUID == getuid() else {
            return
        }

        guard let line = Self.readLine(from: clientFD, limit: Self.maxRequestLineBytes) else {
            _ = Self.writeAll(Response(ok: false, error: "invalid or oversized request").jsonData(), to: clientFD)
            return
        }
        guard let request = Self.parseRequest(line) else {
            _ = Self.writeAll(Response(ok: false, error: "only http and https URLs are supported").jsonData(), to: clientFD)
            return
        }

        let response: Response
        if Thread.isMainThread {
            response = MainActor.assumeIsolated { callback(request) }
        } else {
            let sem = DispatchSemaphore(value: 0)
            var result = Response(ok: false, fallback: true, error: "main thread busy")
            DispatchQueue.main.async {
                result = MainActor.assumeIsolated { callback(request) }
                sem.signal()
            }
            if sem.wait(timeout: .now() + 2.0) == .timedOut {
                response = Response(ok: false, fallback: true, error: "timed out")
            } else {
                response = result
            }
        }
        _ = Self.writeAll(response.jsonData(), to: clientFD)
    }

    static func parseRequest(_ data: Data) -> Request? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawURL = (obj["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: rawURL),
              PCodeBrowserLinkTarget.isWebLink(url)
        else { return nil }

        func nonEmpty(_ key: String) -> String? {
            guard let value = (obj[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty
            else { return nil }
            return value
        }

        return Request(
            url: url,
            cwd: nonEmpty("cwd"),
            projectPath: nonEmpty("project_path"),
            profileID: nonEmpty("profile_id").flatMap(UUID.init(uuidString:)),
            profileName: nonEmpty("profile_name"),
            hostID: nonEmpty("host_id"),
            paneID: nonEmpty("pane_id").flatMap(UUID.init(uuidString:)),
            fromShim: (obj["from_shim"] as? Bool) ?? false,
            checkOnly: (obj["check_only"] as? Bool) ?? false
        )
    }

    // MARK: - Default Workspace Routing

    @MainActor
    static func handleWorkspaceRequest(
        _ request: Request,
        settings: PCodeBrowserSettingsStore = .shared,
        workspace: @autoclosure @MainActor () -> PCodeWorkspace? = PCodeWorkspaceController.navigationWorkspace(),
        activateMainWindow: (() -> Void)? = nil
    ) -> Response {
        guard settings.openLinksIn == .pcode || request.fromSystem else {
            return Response(ok: false, fallback: true, error: "Pcode Browser link handling is off")
        }
        if request.fromShim && !settings.isTerminalOpenRoutingEnabled {
            return Response(ok: false, fallback: true, error: "terminal routing disabled")
        }
        guard PCodeBrowserLinkTarget.isWebLink(request.url) else {
            return Response(ok: false, fallback: true, error: "invalid web link")
        }
        if request.checkOnly {
            return Response(ok: true)
        }
        // Resolving the destination can reopen the last closed window.
        guard let workspace = workspace() else {
            return Response(ok: false, fallback: true, error: "no workspace window")
        }
        let isTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let bringToFront: (PCodeWorkspace, Bool) -> Void = { destination, bringMainWindow in
            if let activateMainWindow {
                if bringMainWindow { activateMainWindow() }
                return
            }
            guard !isTest else { return }
            NSApp.activate(ignoringOtherApps: true)
            if bringMainWindow {
                destination.window?.makeKeyAndOrderFront(nil)
            }
        }

        // Resolve any explicit profile override requested by the caller.
        let explicitProfile: PCodeBrowserProfile? = {
            if let id = request.profileID, let found = settings.profile(id: id) {
                return found
            }
            if let name = request.profileName,
               let found = settings.profiles.first(where: { $0.name.compare(name, options: [.caseInsensitive]) == .orderedSame }) {
                return found
            }
            return nil
        }()

        // Prefer matching a live session pane by pane ID or host ID, unless the caller
        // explicitly requested a different profile or project.
        let matchedPane: PCodeSessionPane? = {
            let candidate: PCodeSessionPane?
            if let paneID = request.paneID, let found = workspace.panes.first(where: { $0.id == paneID }) {
                candidate = found
            } else if let hostID = request.hostID,
                      let found = workspace.panes.first(where: { $0.launchHostID == hostID || $0.composer?.hostID == hostID }) {
                candidate = found
            } else {
                candidate = nil
            }
            guard let pane = candidate else { return nil }
            let paneProfile = pane.browserStore.profileForNewTab()
            if let explicitProfile, explicitProfile.id != paneProfile.id {
                return nil
            }
            if let reqProject = request.projectPath,
               PCodeProfilesConfig.normalizedPath(reqProject) != PCodeProfilesConfig.normalizedPath(pane.projectPath) {
                return nil
            }
            return pane
        }()

        if let pane = matchedPane {
            let destination = workspace.otherOwner(of: pane)
                ?? workspace.revealProject(workspace.projectPath(for: pane))
            if destination.openSessionLink(request.url, from: pane) {
                bringToFront(destination, true)
                let profile = pane.browserStore.profileForNewTab()
                return Response(ok: true, profile: profile.name, space: destination.activeSpace.name)
            }
        }

        // A profile selects an identity, never a destination Space.
        let project = request.destinationProject(history: workspace.allHistory, projects: workspace.allProjectGroups.map(\.path))
        let destination = project.map { workspace.revealProject($0) } ?? workspace
        let preferred = project == nil && request.cwd == nil
            ? destination.activeSpace.profileID.flatMap { settings.profile(id: $0) } : nil
        let profile = explicitProfile ?? preferred ?? settings.defaultProfile(forProject: project ?? request.cwd)
        guard destination.openExternalWebLink(request.url, profileID: profile.id) != nil else {
            return Response(ok: false, fallback: true, error: "could not open link")
        }
        bringToFront(destination, !destination.globalBrowser.isPoppedOut)
        return Response(ok: true, profile: profile.name, space: destination.activeSpace.name)
    }

    // MARK: - Low-level Socket Helpers

    private static func isLive(_ path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }

    private static func readLine(from fd: Int32, limit: Int) -> Data? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count <= limit {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            if let newline = chunk[..<n].firstIndex(of: 0x0A) {
                buffer.append(contentsOf: chunk[..<newline])
                return buffer.count <= limit ? buffer : nil
            }
            buffer.append(contentsOf: chunk[..<n])
        }
        return (!buffer.isEmpty && buffer.count <= limit) ? buffer : nil
    }

    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
    }
}
