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
    }
}
