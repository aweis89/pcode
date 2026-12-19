import AppKit
import Darwin
import Foundation
import Testing
@testable import Ghostty

struct PCodeOpenURLServerTests {
    private static func sendJSON(_ payload: [String: Any], to socketPath: String) throws -> [String: Any] {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        try #require(bytes.count < MemoryLayout.size(ofValue: addr.sun_path))
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(connected == 0)
        var line = try JSONSerialization.data(withJSONObject: payload)
        line.append(0x0A)
        let sent = line.withUnsafeBytes { raw in
            write(fd, raw.baseAddress, raw.count)
        }
        try #require(sent == line.count)
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            data.append(contentsOf: buf[..<n])
            if data.contains(0x0A) { break }
        }
        let lineData = data.split(separator: 0x0A, maxSplits: 1).first.map(Data.init) ?? data
        return try #require(JSONSerialization.jsonObject(with: lineData) as? [String: Any])
    }

    @Test func socketRoundTripsValidWebURLAndRejectsNonWebSchemes() throws {
        // Use /tmp so the AF_UNIX path stays well under macOS's 104-byte sun_path limit.
        let tmpDir = URL(fileURLWithPath: "/tmp").appendingPathComponent("pcode-ou-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let sockPath = tmpDir.appendingPathComponent("open-url.sock").path

        let server = PCodeOpenURLServer()
        var received: PCodeOpenURLServer.Request?
        let started = server.start(path: sockPath) { req in
            received = req
            if req.fromShim {
                return .init(ok: false, fallback: true, error: "disabled")
            }
            return .init(ok: true, profile: "Work", space: "Work")
        }
        try #require(started)
        defer { server.stop() }

        let profileID = UUID()
        let paneID = UUID()
        let okResp = try Self.sendJSON([
            "url": "https://accounts.google.com/o/oauth2/auth",
            "project_path": "/tmp/work/repo",
            "profile_id": profileID.uuidString,
            "pane_id": paneID.uuidString,
            "host_id": "host123",
            "from_shim": false,
        ], to: sockPath)
        #expect(okResp["ok"] as? Bool == true)
        #expect(okResp["profile"] as? String == "Work")
        #expect(okResp["space"] as? String == "Work")
        #expect(received?.url.absoluteString == "https://accounts.google.com/o/oauth2/auth")
        #expect(received?.profileID == profileID)
        #expect(received?.paneID == paneID)
        #expect(received?.hostID == "host123")

        let fallbackResp = try Self.sendJSON([
            "url": "https://example.com",
            "from_shim": true,
        ], to: sockPath)
        #expect(fallbackResp["ok"] as? Bool == false)
        #expect(fallbackResp["fallback"] as? Bool == true)

        let rejected = try Self.sendJSON([
            "url": "file:///etc/passwd",
            "from_shim": false,
        ], to: sockPath)
        #expect(rejected["ok"] as? Bool == false)
        #expect((rejected["error"] as? String)?.contains("http") == true)

        // Oversized (> 64 KiB) request line is rejected cleanly without crashing.
        let huge = String(repeating: "a", count: PCodeOpenURLServer.maxRequestLineBytes + 1024)
        let oversized = try Self.sendJSON([
            "url": "https://example.com/\(huge)",
            "from_shim": false,
        ], to: sockPath)
        #expect(oversized["ok"] as? Bool == false)
    }

    @Test func socketReplacesStaleSocketButRefusesRegularFileOrLiveSocket() throws {
        let tmpDir = URL(fileURLWithPath: "/tmp").appendingPathComponent("pcode-ou-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Refuses to unlink a regular file.
        let regularPath = tmpDir.appendingPathComponent("regular.sock").path
        try "keep".write(toFile: regularPath, atomically: true, encoding: .utf8)
        let server = PCodeOpenURLServer()
        #expect(!server.start(path: regularPath) { _ in .init(ok: true) })
        #expect(try String(contentsOfFile: regularPath, encoding: .utf8) == "keep")

        // Replaces a stale dead socket, and a second server refuses to hijack the live one.
        let stalePath = tmpDir.appendingPathComponent("stale.sock").path
        let rawFD = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(rawFD >= 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(stalePath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(rawFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        close(rawFD)

        #expect(server.start(path: stalePath) { _ in .init(ok: true) })
        defer { server.stop() }
        let rival = PCodeOpenURLServer()
        #expect(!rival.start(path: stalePath) { _ in .init(ok: true) })
    }

    @Test @MainActor func workspaceRequestRespectsSettingsAndCheckOnly() {
        let suite = "pcode.openurl.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PCodeBrowserSettingsStore(defaults: defaults, profileDeleted: { _ in })
        let req = PCodeOpenURLServer.Request(
            url: URL(string: "https://example.com")!,
            fromShim: true,
            checkOnly: true
        )

        var lookups = 0
        func reopen() -> PCodeWorkspace? {
            lookups += 1
            return nil
        }

        // Default Browser: rejected with fallback.
        let systemResp = PCodeOpenURLServer.handleWorkspaceRequest(req, settings: settings, workspace: reopen())
        #expect(!systemResp.ok && systemResp.fallback)

        // Pcode Browser with routeTerminalOpen off: shim check rejected with fallback.
        settings.setOpenLinksIn(.pcode)
        let offResp = PCodeOpenURLServer.handleWorkspaceRequest(req, settings: settings, workspace: reopen())
        #expect(!offResp.ok && offResp.fallback)

        // Pcode Browser with routeTerminalOpen on: check_only succeeds without needing a workspace.
        settings.setRouteTerminalOpen(true)
        let onResp = PCodeOpenURLServer.handleWorkspaceRequest(req, settings: settings, workspace: reopen())
        #expect(onResp.ok && !onResp.fallback)
        let invalid = PCodeOpenURLServer.handleWorkspaceRequest(
            .init(url: URL(string: "file:///tmp/test")!), settings: settings, workspace: reopen())
        #expect(!invalid.ok && invalid.fallback)
        #expect(lookups == 0)

        let accepted = PCodeOpenURLServer.handleWorkspaceRequest(
            .init(url: req.url), settings: settings, workspace: reopen())
        #expect(accepted.error == "no workspace window")
        #expect(lookups == 1)
    }

    /// A link macOS hands Pcode as the default browser opens whatever Open
    /// Links In says: declining would send it back to Pcode in a loop.
    @Test @MainActor func systemDefaultBrowserRequestIgnoresOpenLinksIn() {
        let suite = "pcode.openurl.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PCodeBrowserSettingsStore(defaults: defaults, profileDeleted: { _ in })
        #expect(settings.openLinksIn != .pcode)
        let url = URL(string: "https://example.com")!

        let socketResp = PCodeOpenURLServer.handleWorkspaceRequest(
            .init(url: url), settings: settings, workspace: nil)
        #expect(socketResp.error == "Pcode Browser link handling is off")

        let systemResp = PCodeOpenURLServer.handleWorkspaceRequest(
            .init(url: url, fromSystem: true), settings: settings, workspace: nil)
        #expect(systemResp.error == "no workspace window")
    }

    @Test func destinationUsesCanonicalProjectsAndIgnoresUnrelatedShellDirectories() throws {
        let url = try #require(URL(string: "https://example.com"))
        let history = [try PCodeSessionSearchTests.info("s", name: "Work", workspace: "/tree", project: "/repo")]
        func project(_ cwd: String?, explicit: String? = nil) -> String? {
            PCodeOpenURLServer.Request(url: url, cwd: cwd, projectPath: explicit)
                .destinationProject(history: history, projects: ["/repo", "/repo/nested"])
        }
        #expect(project(nil) == nil)
        #expect(project("/repo-other") == nil)
        #expect(project("/repo/nested/src") == "/repo/nested")
        #expect(project("/tree") == "/repo")
        #expect(project("/repo", explicit: "/elsewhere") == "/elsewhere")
    }

    @Test func socketRequestsCannotClaimSystemOrigin() throws {
        let line = Data(#"{"url":"https://example.com","from_system":true}"#.utf8)
        let req = try #require(PCodeOpenURLServer.parseRequest(line))
        #expect(!req.fromSystem)
    }

    @Test @MainActor func systemURLHandlerQueuesWebLinksUntilWorkspaceExists() {
        let handler = PCodeSystemURLHandler()
        handler.workspaceModeEnabled = { true }
        handler.workspace = { nil }
        var fallbacks: [URL] = []
        handler.fallbackOpener = { fallbacks.append($0) }

        handler.open(URL(string: "mailto:a@example.com")!, fromSelf: false)
        handler.open(URL(string: "https://example.com/a")!, fromSelf: false)
        #expect(handler.pending.map(\.url.absoluteString) == ["https://example.com/a"])
        #expect(handler.pending.first?.fromSystem == true)

        for i in 0..<(PCodeSystemURLHandler.maxPending + 4) {
            handler.open(URL(string: "https://example.com/\(i)")!, fromSelf: false)
        }
        #expect(handler.pending.count == PCodeSystemURLHandler.maxPending)
        // Overflow goes to another browser instead of being dropped.
        #expect(fallbacks.count == 5)

        // Still no workspace: flushing keeps them queued rather than dropping them.
        handler.flushPending()
        #expect(handler.pending.count == PCodeSystemURLHandler.maxPending)
        #expect(fallbacks.count == 5)
    }

    @Test func appURLNamesASpace() {
        func space(_ s: String) -> PCodeSurface? { PCodeSystemURLHandler.space(from: URL(string: s)!) }
        #expect(space("pcode://space/board") == .board)
        #expect(space("pcode://space/terminal")?.showAction == .showTerminal)
        #expect(space("pcode://space/Sessions") == .sessions)
        #expect(space("PCODE://space/browser/") == .browser)
        #expect(space("pcode://space/nope") == nil)
        #expect(space("pcode://space/board/extra") == nil)
        #expect(space("pcode://palette/board") == nil)
        #expect(space("https://space/board") == nil)
    }

    @Test @MainActor func onlyAcceptedSystemLinksResolveWorkspaceBeforeRouting() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let restored = PCodeWorkspace(ghostty: ghostty)
        defer { restored.browserRegistry.stop() }
        let handler = PCodeSystemURLHandler()
        var steps: [String] = []
        handler.workspace = { steps.append("restore"); return restored }
        handler.route = { request, workspace in
            #expect(workspace === restored)
            #expect(request.fromSystem)
            steps.append(request.url.absoluteString)
            return .init(ok: true)
        }
        handler.showSpace = { surface, workspace in
            #expect(workspace === restored)
            steps.append(surface.rawValue)
        }
        handler.flushPending()
        handler.open(URL(string: "mailto:someone@example.com")!, fromSelf: false)
        handler.open(URL(string: "pcode://space/unknown")!, fromSelf: false)
        #expect(steps.isEmpty)
        handler.open(URL(string: "https://example.com/a")!, fromSelf: false)
        handler.open(URL(string: "pcode://space/board")!, fromSelf: false)
        #expect(steps == ["restore", "https://example.com/a", "restore", "board"])
    }

    @Test @MainActor func appURLQueuesLatestSpaceUntilWorkspaceExists() {
        let handler = PCodeSystemURLHandler()
        handler.workspaceModeEnabled = { true }
        handler.workspace = { nil }
        var shown: [PCodeSurface] = []
        handler.showSpace = { space, _ in shown.append(space) }
        var fallbacks: [URL] = []
        handler.fallbackOpener = { fallbacks.append($0) }

        handler.open(URL(string: "pcode://space/browser")!, fromSelf: false)
        handler.open(URL(string: "pcode://space/board")!, fromSelf: false)
        #expect(handler.pendingSpace == .board)
        #expect(handler.pending.isEmpty)
        #expect(fallbacks.isEmpty)
        // Still no workspace: flushing keeps it queued.
        handler.flushPending()
        #expect(shown.isEmpty)
        #expect(handler.pendingSpace == .board)

        // Unknown app URLs are ignored, never handed to another browser.
        handler.open(URL(string: "pcode://nope")!, fromSelf: false)
        #expect(handler.pendingSpace == .board)
        #expect(fallbacks.isEmpty)
    }

    /// Without workspace mode no window ever flushes the queue.
    @Test @MainActor func systemURLHandlerFallsBackWithoutWorkspaceMode() {
        let handler = PCodeSystemURLHandler()
        handler.workspaceModeEnabled = { false }
        handler.workspace = { nil }
        var fallbacks: [URL] = []
        handler.fallbackOpener = { fallbacks.append($0) }

        handler.open(URL(string: "https://example.com/a")!, fromSelf: false)
        #expect(handler.pending.isEmpty)
        #expect(fallbacks.map(\.absoluteString) == ["https://example.com/a"])
    }

    @Test func htmlDocumentsAreRecognized() {
        #expect(PCodeSystemURLHandler.isHTMLDocument("/tmp/Index.HTML"))
        #expect(PCodeSystemURLHandler.isHTMLDocument("/tmp/a.htm"))
        #expect(!PCodeSystemURLHandler.isHTMLDocument("/tmp/run.sh"))
        #expect(!PCodeSystemURLHandler.isHTMLDocument("/tmp/dir"))
    }

    @Test func terminalEnvironmentSetsContextAlwaysAndShimsOnlyWhenEnabled() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-shims-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let shims = PCodeOpenURLServer.ShimPaths(
            helperPath: tmpDir.appendingPathComponent("bin/pcode-browser").path,
            shimDir: tmpDir.appendingPathComponent("shims").path,
            openShimPath: tmpDir.appendingPathComponent("shims/open").path
        )

        let off = PCodeOpenURLServer.terminalEnvironment(
            projectPath: "/tmp/proj",
            socketPath: "/tmp/open-url.sock",
            enableShims: false,
            existingEnv: ["PATH": "/usr/bin:/bin"],
            shims: shims
        )
        #expect(off["PCODE_OPEN_URL_SOCKET"] == "/tmp/open-url.sock")
        #expect(off["PCODE_PROJECT_PATH"] == "/tmp/proj")
        #expect(off["BROWSER"] == nil)
        #expect(off["PCODE_OPEN_SHIM_DIR"] == nil)
        #expect(off["PATH"] == nil)

        let on = PCodeOpenURLServer.terminalEnvironment(
            projectPath: "/tmp/proj",
            socketPath: "/tmp/open-url.sock",
            enableShims: true,
            pcodeBinaryPath: "/usr/local/bin/pcode",
            existingEnv: ["PATH": "/usr/bin:/bin"],
            shims: shims
        )
        #expect(on["BROWSER"] == shims.helperPath)
        #expect(on["PCODE_BROWSER_HELPER"] == shims.helperPath)
        #expect(on["PCODE_OPEN_SHIM_DIR"] == shims.shimDir)
        #expect(on["PCODE_OPEN_URL_BIN"] == "/usr/local/bin/pcode")
        #expect(on["PATH"] == "\(shims.shimDir):/usr/bin:/bin")
        #expect(FileManager.default.isExecutableFile(atPath: shims.helperPath))
        #expect(FileManager.default.isExecutableFile(atPath: shims.openShimPath))

        // Respects a user-configured BROWSER if already present.
        let custom = PCodeOpenURLServer.terminalEnvironment(
            projectPath: "/tmp/proj",
            socketPath: "/tmp/open-url.sock",
            enableShims: true,
            existingEnv: ["BROWSER": "/custom/browser", "PATH": "/usr/bin:/bin"],
            shims: shims
        )
        #expect(custom["BROWSER"] == nil)
        #expect(custom["PCODE_OPEN_SHIM_DIR"] == shims.shimDir)
    }

    @Test func openShimForwardsBareWebURLAndPassesFlagsThrough() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-shimrun-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let shims = PCodeOpenURLServer.ShimPaths(
            helperPath: tmpDir.appendingPathComponent("bin/pcode-browser").path,
            shimDir: tmpDir.appendingPathComponent("shims").path,
            openShimPath: tmpDir.appendingPathComponent("shims/open").path
        )
        #expect(PCodeOpenURLServer.ensureShimsInstalled(paths: shims))

        // Fake `pcode` records its argv so we verify interception without touching macOS `open`.
        let logFile = tmpDir.appendingPathComponent("called.log").path
        let fakePCode = tmpDir.appendingPathComponent("fake-pcode").path
        let fakeScript = "#!/bin/sh\nprintf '%s\\n' \"$*\" > '\(logFile)'\nexit 0\n"
        try fakeScript.write(toFile: fakePCode, atomically: true, encoding: .utf8)
        chmod(fakePCode, 0o700)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: shims.openShimPath)
        proc.arguments = ["https://example.com/auth?ok=1"]
        proc.environment = ["PATH": "/usr/bin:/bin", "PCODE_OPEN_URL_BIN": fakePCode]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
        let logged = try String(contentsOfFile: logFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(logged == "open-url --from-open-shim https://example.com/auth?ok=1")

        // Double-dash before URL is also intercepted.
        try FileManager.default.removeItem(atPath: logFile)
        let dashProc = Process()
        dashProc.executableURL = URL(fileURLWithPath: shims.openShimPath)
        dashProc.arguments = ["--", "http://localhost:8080/cb"]
        dashProc.environment = ["PATH": "/usr/bin:/bin", "PCODE_OPEN_URL_BIN": fakePCode]
        try dashProc.run()
        dashProc.waitUntilExit()
        #expect(dashProc.terminationStatus == 0)
        let dashLogged = try String(contentsOfFile: logFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(dashLogged == "open-url --from-open-shim http://localhost:8080/cb")

        // Mixed-case scheme works via browserHelperScript too.
        try FileManager.default.removeItem(atPath: logFile)
        let helperProc = Process()
        helperProc.executableURL = URL(fileURLWithPath: shims.helperPath)
        helperProc.arguments = ["Https://example.com/mixed"]
        helperProc.environment = ["PATH": "/usr/bin:/bin", "PCODE_OPEN_URL_BIN": fakePCode]
        try helperProc.run()
        helperProc.waitUntilExit()
        #expect(helperProc.terminationStatus == 0)
        let helperLogged = try String(contentsOfFile: logFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(helperLogged == "open-url --from-shim Https://example.com/mixed")

        // PCODE_OPEN_SHIM_IN_FLIGHT=1 bypasses fakePCode (would exec /usr/bin/open, tested with -h or nonexistent file).
        try FileManager.default.removeItem(atPath: logFile)
        let flagProc = Process()
        flagProc.executableURL = URL(fileURLWithPath: shims.openShimPath)
        flagProc.arguments = ["-a", "NonExistentAppForPCodeTest", "https://example.com"]
        flagProc.environment = ["PATH": "/usr/bin:/bin", "PCODE_OPEN_URL_BIN": fakePCode]
        flagProc.standardError = FileHandle.nullDevice
        try flagProc.run()
        flagProc.waitUntilExit()
        #expect(!FileManager.default.fileExists(atPath: logFile))
    }
}
