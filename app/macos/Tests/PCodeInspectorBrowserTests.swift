import CoreGraphics
import Darwin
import Foundation
import Testing
import WebKit
@testable import Ghostty

struct PCodeInspectorBrowserTests {
    @Test @MainActor
    func tabMetadataAndOpenBrowser() {
        #expect(PCodeInspectorTab.browser.title == "Browser")
        #expect(PCodeInspectorTab.browser.systemImage == "globe")

        let state = PCodeInspectorState()
        state.close()
        #expect(!state.isOpen)
        state.openBrowser()
        #expect(state.isOpen)
        #expect(state.activeTab == .browser)
    }

    @Test @MainActor
    func normalizeURLHandlesLocalhostAndBareDomains() {
        #expect(PCodeInspectorBrowserStore.normalizeURL("localhost:3000")?.absoluteString == "http://localhost:3000")
        #expect(PCodeInspectorBrowserStore.normalizeURL("127.0.0.1:8080/api")?.absoluteString == "http://127.0.0.1:8080/api")
        #expect(PCodeInspectorBrowserStore.normalizeURL("example.com/docs")?.absoluteString == "https://example.com/docs")
        #expect(PCodeInspectorBrowserStore.normalizeURL("https://github.com")?.absoluteString == "https://github.com")
        #expect(PCodeInspectorBrowserStore.normalizeURL("HTTPS://github.com")?.absoluteString == "HTTPS://github.com")
        #expect(PCodeInspectorBrowserStore.normalizeURL("about:blank")?.absoluteString == "about:blank")
        #expect(PCodeInspectorBrowserStore.normalizeURL("   ") == nil)
    }

    @Test @MainActor
    func humanHandoffPausesAndResumes() async {
        let store = PCodeBrowserTabTests.makeStore()
        let task = Task { @MainActor in
            await store.performRPCAction("request_human", params: ["reason": "Sign in to GitHub"])
        }

        // Let the task suspend on the human handoff continuation.
        await Task.yield()
        #expect(store.isWaitingForHuman)
        #expect(store.humanHandoffReason == "Sign in to GitHub")

        store.resumeAgent()
        let result = await task.value
        #expect((result["ok"] as? Bool) == true)
        #expect((result["status"] as? String) == "resumed")
        #expect(!store.isWaitingForHuman)
        #expect(store.humanHandoffReason == nil)
    }

    @Test @MainActor
    func humanHandoffCancelReturnsError() async {
        let store = PCodeBrowserTabTests.makeStore()
        let task = Task { @MainActor in
            await store.performRPCAction("request_human", params: ["reason": "Enter 2FA"])
        }

        await Task.yield()
        #expect(store.isWaitingForHuman)

        store.cancelHumanHandoff()
        let result = await task.value
        #expect((result["ok"] as? Bool) == false)
        #expect((result["status"] as? String) == "cancelled")
        #expect(!store.isWaitingForHuman)
    }

    @Test @MainActor
    func takeControlHoldsSubsequentAgentActionUntilResumed() async {
        let store = PCodeBrowserTabTests.makeStore()
        store.takeControl()
        #expect(store.isPausedByUser)

        let task = Task { @MainActor in
            await store.performRPCAction("console_logs", params: [:])
        }

        await Task.yield()
        store.resumeAgent()
        let result = await task.value
        #expect((result["ok"] as? Bool) == true)
        #expect(!store.isPausedByUser)
    }

    // MARK: - PCODE-11: Console Token Redaction & Main-Frame `data:` Guard

    @Test @MainActor
    func consoleHookRedactsAPIKeysAndTokens() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        store.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        store.webView.loadHTMLString("<html><body>ok</body></html>", baseURL: URL(string: "http://localhost/")!)
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !store.webView.isLoading, store.webView.url != nil { break }
        }

        let secrets = [
            "Bearer eyJhbGciOiJIUzI1NiJ9.payload.signature",
            "Basic dXNlcjpwYXNz",
            "sk-proj-1234567890abcdefghij1234",
            "ghp_1234567890abcdefghij1234",
            "github_pat_11ABCDEF0123456789_abcdef",
            "AIzaSyDaGmWKa4JsXZ-HjGw7ISLn_3namBGewQe",
            "xoxb-123456789012-1234567890123-abcdefGHIJKL",
        ]
        let benign = "task-1234567890abcdefghij1234"
        let js = (secrets + [benign])
            .map { "console.log(\(String(reflecting: "msg=" + $0)));" }
            .joined(separator: "\n")
        _ = try await store.webView.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page)

        for _ in 0..<60 where store.activeTab.consoleEntries.count < secrets.count + 1 {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let messages = store.activeTab.consoleEntries.map(\.message)
        #expect(messages.count >= secrets.count + 1)
        for secret in secrets {
            #expect(!messages.contains(where: { $0.contains(secret) }))
        }
        #expect(messages.filter { $0 == "msg=[REDACTED_TOKEN]" }.count == secrets.count)
        #expect(messages.contains("msg=\(benign)"))
    }

    @Test @MainActor
    func mainFrameDataNavigationPromptsUser() async throws {
        let (store, _, prompt) = PCodeBrowserProfileTrustTests.makeStore()
        try await PCodeBrowserProfileTrustTests.loadAsUser(
            store.activeTab,
            #"<a id="go" href="data:text/html,<h1>untrusted</h1>">Go</a>"#
        )

        let ref = await PCodeBrowserProfileTrustTests.firstRef(store)
        let clickResult = await store.performRPCAction("click", params: ["ref": ref])
        #expect(prompt.hosts == ["data:"])
        #expect((clickResult["ok"] as? Bool) == false)
        #expect((clickResult["blocked_host"] as? String) == "data:")
    }

    // MARK: - PCODE-09: DebugSocket & DebugSnapshot Hardening

    @Test
    func debugSocketRequestLineCapEnforced() throws {
        #expect(DebugSocket.maxRequestLineBytes == 1_048_576)

        // Error reply is valid JSON matching the protocol.
        let replyObj = try #require(
            try JSONSerialization.jsonObject(with: DebugSocket.requestTooLargeReply) as? [String: Any]
        )
        #expect(replyObj["ok"] as? Bool == false)
        #expect(replyObj["error"] as? String == "request too large")

        // Normal multi-line framing.
        var buffer = Data("{\"cmd\":\"ping\"}\n{\"cmd\":\"dump\"}\n".utf8)
        #expect(DebugSocket.nextRequestLine(from: &buffer, limit: 64) == .line(Data("{\"cmd\":\"ping\"}".utf8)))
        #expect(DebugSocket.nextRequestLine(from: &buffer, limit: 64) == .line(Data("{\"cmd\":\"dump\"}".utf8)))
        #expect(DebugSocket.nextRequestLine(from: &buffer, limit: 64) == .needMore)

        // Exact limit succeeds.
        var exact = Data(repeating: 0x61, count: 64)
        exact.append(0x0A)
        #expect(DebugSocket.nextRequestLine(from: &exact, limit: 64) == .line(Data(repeating: 0x61, count: 64)))

        // Unterminated frame exceeding limit is rejected and clears buffer.
        var unterminated = Data(repeating: 0x61, count: 65)
        #expect(DebugSocket.nextRequestLine(from: &unterminated, limit: 64) == .tooLarge)
        #expect(unterminated.isEmpty)

        // Terminated frame exceeding limit before `\n` is also rejected.
        var oversizedLine = Data(repeating: 0x61, count: 65)
        oversizedLine.append(0x0A)
        #expect(DebugSocket.nextRequestLine(from: &oversizedLine, limit: 64) == .tooLarge)
        #expect(oversizedLine.isEmpty)
    }

    @Test
    func debugCommandsWaitRegexCapAndBackgroundEvaluation() async throws {
        #expect(DebugCommands.maxWaitPatternBytes == 4096)

        _ = try DebugCommands.compileWaitRegex(String(repeating: "a", count: 4096))
        #expect(throws: DebugCommands.Failure.self) {
            _ = try DebugCommands.compileWaitRegex(String(repeating: "a", count: 4097))
        }

        let regex = try DebugCommands.compileWaitRegex("^ready:\\s+\\d+$")
        let (matched, deliveredOnMain): (Bool, Bool) = await withCheckedContinuation { cont in
            DebugCommands.matchWaitRegex(regex, in: "booting\nready: 42\ndone") { found in
                cont.resume(returning: (found, Thread.isMainThread))
            }
        }
        #expect(matched)
        #expect(deliveredOnMain)

        let notMatched: Bool = await withCheckedContinuation { cont in
            DebugCommands.matchWaitRegex(regex, in: "still booting") { found in
                cont.resume(returning: found)
            }
        }
        #expect(!notMatched)
    }

    @Test
    func debugSnapshotValidatesOutputPaths() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("pcode-snap-test-\(UUID().uuidString)")
        let fakeHome = sandbox.appendingPathComponent("home")
        let allowedTmp = sandbox.appendingPathComponent("tmp")
        let allowedSnapshots = fakeHome.appendingPathComponent(".local/state/pcode/snapshots")
        let protectedSSH = fakeHome.appendingPathComponent(".ssh")
        let protectedConfig = fakeHome.appendingPathComponent(".config")
        let protectedLibrary = fakeHome.appendingPathComponent("Library")
        let outsideDir = sandbox.appendingPathComponent("outside")
        try fm.createDirectory(at: allowedTmp, withIntermediateDirectories: true)
        try fm.createDirectory(at: protectedSSH, withIntermediateDirectories: true)
        try fm.createDirectory(at: protectedConfig, withIntermediateDirectories: true)
        try fm.createDirectory(at: protectedLibrary, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }

        let allowedRoots = ["/tmp", "/private/tmp", allowedTmp.path, allowedSnapshots.path]
        func validate(_ path: String, kind: DebugSnapshot.OutputTargetKind) throws -> String {
            try DebugSnapshot.validateOutputPath(
                path,
                kind: kind,
                allowedRoots: allowedRoots,
                homeDirectory: fakeHome.path
            )
        }

        // Allowed destinations.
        let tmpSnap = try validate("/tmp/pcode-test-shot.png", kind: .pngFile)
        #expect(tmpSnap == "/private/tmp/pcode-test-shot.png")
        let privateTmpSnap = try validate("/private/tmp/sub/shot.png", kind: .pngFile)
        #expect(privateTmpSnap == "/private/tmp/sub/shot.png")
        let customTmpSnap = try validate(allowedTmp.appendingPathComponent("shot.png").path, kind: .pngFile)
        #expect(customTmpSnap.hasSuffix("/tmp/shot.png"))
        let homeSnap = try validate("~/.local/state/pcode/snapshots/run1/frame.png", kind: .pngFile)
        #expect(homeSnap.hasSuffix("/.local/state/pcode/snapshots/run1/frame.png"))
        _ = try validate("/tmp/pcode-test-recording", kind: .directory)
        _ = try validate("~/.local/state/pcode/snapshots", kind: .directory)

        // Extension requirement for `snap`.
        #expect(throws: DebugCommands.Failure.self) { _ = try validate("/tmp/shot.jpg", kind: .pngFile) }
        #expect(throws: DebugCommands.Failure.self) { _ = try validate("/tmp/shot", kind: .pngFile) }
        #expect(throws: DebugCommands.Failure.self) { _ = try validate("/tmp/.png", kind: .pngFile) }

        // Hidden dotfiles and hidden subdirectories refused.
        #expect(throws: DebugCommands.Failure.self) { _ = try validate("/tmp/.hidden.png", kind: .pngFile) }
        #expect(throws: DebugCommands.Failure.self) { _ = try validate("/tmp/.secret/shot.png", kind: .pngFile) }
        #expect(throws: DebugCommands.Failure.self) { _ = try validate("~/.local/state/pcode/snapshots/.hidden.png", kind: .pngFile) }
        #expect(throws: DebugCommands.Failure.self) { _ = try validate("/tmp/.hidden-rec", kind: .directory) }

        // Protected directories, outside paths, relative paths, and traversal refused.
        #expect(throws: DebugCommands.Failure.self) { _ = try validate("~/.ssh/shot.png", kind: .pngFile) }
        #expect(throws: DebugCommands.Failure.self) { _ = try validate("~/.config/pcode/shot.png", kind: .pngFile) }
        #expect(throws: DebugCommands.Failure.self) { _ = try validate("~/Library/shot.png", kind: .pngFile) }
        #expect(throws: DebugCommands.Failure.self) { _ = try validate(outsideDir.appendingPathComponent("shot.png").path, kind: .pngFile) }
        #expect(throws: DebugCommands.Failure.self) { _ = try validate("/etc/shot.png", kind: .pngFile) }
        #expect(throws: DebugCommands.Failure.self) { _ = try validate("shot.png", kind: .pngFile) }
        #expect(throws: DebugCommands.Failure.self) { _ = try validate("/tmp/../etc/shot.png", kind: .pngFile) }

        // Symlinked parent escaping allowed root is refused.
        let escapeParent = allowedTmp.appendingPathComponent("link-to-ssh")
        try fm.createSymbolicLink(at: escapeParent, withDestinationURL: protectedSSH)
        #expect(throws: DebugCommands.Failure.self) {
            _ = try validate(escapeParent.appendingPathComponent("shot.png").path, kind: .pngFile)
        }

        // Symlink at the target path itself is refused.
        let targetLink = allowedTmp.appendingPathComponent("target-link.png")
        try fm.createSymbolicLink(at: targetLink, withDestinationURL: outsideDir.appendingPathComponent("real.png"))
        #expect(throws: DebugCommands.Failure.self) {
            _ = try validate(targetLink.path, kind: .pngFile)
        }

        // Dangling parent symlink is refused.
        let danglingParent = allowedTmp.appendingPathComponent("dangling-parent")
        try fm.createSymbolicLink(at: danglingParent, withDestinationURL: fakeHome.appendingPathComponent(".ssh/nonexistent"))
        #expect(throws: DebugCommands.Failure.self) {
            _ = try validate(danglingParent.appendingPathComponent("shot.png").path, kind: .pngFile)
        }
    }

    @Test
    func debugSnapshotWrites0600AndRefusesSymlinkTargets() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("pcode-snap-io-\(UUID().uuidString)")
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }

        let ctx = try #require(CGContext(
            data: nil,
            width: 2,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: DebugSnapshot.srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        let image = try #require(ctx.makeImage())

        // Regular PNG output gets 0600 permissions and valid PNG signature.
        let regularPNG = sandbox.appendingPathComponent("shot.png")
        try DebugSnapshot.writePNG(image, to: regularPNG.path)
        var pngStat = stat()
        #expect(lstat(regularPNG.path, &pngStat) == 0)
        #expect((pngStat.st_mode & 0o777) == 0o600)
        let pngBytes = try Data(contentsOf: regularPNG)
        #expect(pngBytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))

        // Regular JSON/private file output also gets 0600 permissions.
        let regularIndex = sandbox.appendingPathComponent("index.json")
        try DebugSnapshot.writePrivateFile(Data("{\"frames\":1}".utf8), to: regularIndex.path)
        var indexStat = stat()
        #expect(lstat(regularIndex.path, &indexStat) == 0)
        #expect((indexStat.st_mode & 0o777) == 0o600)

        // Writing a PNG to a symlink target fails via O_NOFOLLOW without touching the destination.
        let pngDecoy = sandbox.appendingPathComponent("decoy.png")
        let pngLink = sandbox.appendingPathComponent("link.png")
        try fm.createSymbolicLink(at: pngLink, withDestinationURL: pngDecoy)
        #expect(throws: DebugCommands.Failure.self) {
            try DebugSnapshot.writePNG(image, to: pngLink.path)
        }
        #expect(!fm.fileExists(atPath: pngDecoy.path))

        // Writing index.json to a symlink pointing at an existing file fails without overwriting it.
        let existingTarget = sandbox.appendingPathComponent("keep.json")
        try Data("original".utf8).write(to: existingTarget)
        let indexLink = sandbox.appendingPathComponent("index-link.json")
        try fm.createSymbolicLink(at: indexLink, withDestinationURL: existingTarget)
        #expect(throws: DebugCommands.Failure.self) {
            try DebugSnapshot.writePrivateFile(Data("overwritten".utf8), to: indexLink.path)
        }
        #expect(try Data(contentsOf: existingTarget) == Data("original".utf8))
    }

    @Test func debugSnapshotClipsFlippedZeroBoundsAndStrokeShapeMasks() throws {
        func render(_ root: CALayer, size: Int = 40) throws -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: size * size * 4)
            let ctx = try #require(CGContext(
                data: &bytes, width: size, height: size, bitsPerComponent: 8,
                bytesPerRow: size * 4, space: DebugSnapshot.srgb,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            var terminals = 0
            DebugSnapshot.draw(root, in: ctx, flipped: false, terminals: &terminals)
            return bytes
        }
        // Pixel alpha at top-left bitmap coordinates (row 0 = visual top in CGContext buffer).
        func alpha(_ bytes: [UInt8], x: Int, y: Int, size: Int = 40) -> UInt8 {
            bytes[(y * size + x) * 4 + 3]
        }

        // 1. Flipped container with SwiftUI's zero-bounds CAShapeLayer clip (top half visible).
        let flippedHost = CALayer()
        flippedHost.bounds = CGRect(x: 0, y: 0, width: 40, height: 40)
        flippedHost.isGeometryFlipped = true
        let child = CALayer()
        child.frame = CGRect(x: 0, y: 0, width: 40, height: 40)
        child.backgroundColor = CGColor(red: 1, green: 0, blue: 0, alpha: 1)
        flippedHost.addSublayer(child)
        let zeroMask = CAShapeLayer()
        zeroMask.bounds = .zero
        zeroMask.position = CGPoint(x: 5, y: 0)
        zeroMask.path = CGPath(rect: CGRect(x: 0, y: 0, width: 30, height: 15), transform: nil)
        flippedHost.mask = zeroMask

        let flippedBytes = try render(flippedHost)
        // Visual top half (y = 8) inside x = 5..<35 is drawn; left margin (x = 2) and bottom half (y = 30) are clipped.
        #expect(alpha(flippedBytes, x: 20, y: 8) > 200)
        #expect(alpha(flippedBytes, x: 2, y: 8) == 0)
        #expect(alpha(flippedBytes, x: 20, y: 30) == 0)

        // 2. Non-zero stroke-only CAShapeLayer mask uses maskImage so the unfilled center stays transparent.
        let strokeHost = CALayer()
        strokeHost.bounds = CGRect(x: 0, y: 0, width: 40, height: 40)
        let fill = CALayer()
        fill.frame = CGRect(x: 0, y: 0, width: 40, height: 40)
        fill.backgroundColor = CGColor(red: 0, green: 1, blue: 0, alpha: 1)
        strokeHost.addSublayer(fill)
        let strokeMask = CAShapeLayer()
        strokeMask.frame = CGRect(x: 0, y: 0, width: 40, height: 40)
        strokeMask.path = CGPath(rect: CGRect(x: 6, y: 6, width: 28, height: 28), transform: nil)
        strokeMask.fillColor = nil
        strokeMask.strokeColor = CGColor(gray: 0, alpha: 1)
        strokeMask.lineWidth = 4
        strokeHost.mask = strokeMask

        let strokeBytes = try render(strokeHost)
        #expect(alpha(strokeBytes, x: 6, y: 20) > 200)
        #expect(alpha(strokeBytes, x: 20, y: 20) == 0)
    }
}
