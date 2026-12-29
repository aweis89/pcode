import Foundation
import JSONRPC
import Testing
@testable import Pcode

/// Language-server settings, editor hints, direnv and the "not installed" re-check.
struct LSPSettingsTests {
    // MARK: - Settings model

    @Test @MainActor func settingsModelRoundTripsOverrides() throws {
        let defaults = try Self.scratchDefaults()
        let model = Self.model(defaults: defaults)
        #expect(model.commandLine(for: "python").isEmpty)
        #expect(!model.canReset(id: "python"))

        model.setCommandLine("  pylsp --verbose ", id: "python")
        model.setEnabled(false, id: "go")
        #expect(LSPConfigStore.loadOverrides(defaults: defaults) == [
            LSPServerOverride(id: "python", command: LSPCommand("pylsp", ["--verbose"])),
            LSPServerOverride(id: "go", isEnabled: false),
        ])
        #expect(model.registry.server(id: "python")?.commands == [LSPCommand("pylsp", ["--verbose"])])
        #expect(model.registry.server(id: "go")?.isEnabled == false)

        // A fresh model (Settings reopened) reads the saved values back.
        let reopened = Self.model(defaults: defaults)
        #expect(reopened.commandLine(for: "python") == "pylsp --verbose")
        #expect(reopened.canReset(id: "go"))

        // Re-enabling matches the built-in value, so the override goes away; an empty
        // command means auto-detect again.
        reopened.setEnabled(true, id: "go")
        reopened.setCommandLine("", id: "python")
        #expect(LSPConfigStore.loadOverrides(defaults: defaults).isEmpty)
    }

    @Test @MainActor func resetClearsOverrideAndDismissedHint() throws {
        let defaults = try Self.scratchDefaults()
        let dismissals = LSPHintDismissals(defaults: defaults)
        let model = Self.model(defaults: defaults, dismissals: dismissals)
        model.setCommandLine("/opt/rust-analyzer", id: "rust")
        dismissals.dismiss("rust")
        dismissals.dismiss("go")
        #expect(model.canReset(id: "go"))

        model.reset(id: "rust")
        #expect(LSPConfigStore.loadOverrides(defaults: defaults).isEmpty)
        #expect(!dismissals.isDismissed("rust"))
        #expect(dismissals.isDismissed("go"))
        #expect(!model.canReset(id: "rust"))
    }

    @Test @MainActor func dismissalsPersistPerServer() throws {
        let defaults = try Self.scratchDefaults()
        LSPHintDismissals(defaults: defaults).dismiss("python")
        let reloaded = LSPHintDismissals(defaults: defaults)
        #expect(reloaded.isDismissed("python"))
        #expect(!reloaded.isDismissed("go"))
        reloaded.restore("python")
        #expect(!LSPHintDismissals(defaults: defaults).isDismissed("python"))
    }

    @Test @MainActor func settingsModelResolvesEachServer() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeGopls = try Self.writeExecutable("gopls", in: dir)
        let model = Self.model(defaults: try Self.scratchDefaults(), path: dir.path)
        model.refresh()
        try await Self.waitUntil { model.resolutions["go"].map { $0 != .checking } ?? false }
        #expect(model.resolutions["go"] == .found(fakeGopls))
        model.setEnabled(false, id: "go")
        try await Self.waitUntil { model.resolutions["go"] == .unavailable(.disabled) }
    }

    @Test @MainActor func refreshIfNeededCachesProbesUntilExplicitCheckAgain() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeGopls = try Self.writeExecutable("gopls", in: dir)
        let captures = LSPCounter()
        let defaults = try Self.scratchDefaults()
        let model = LSPSettingsModel(
            defaults: defaults,
            dismissals: LSPHintDismissals(defaults: defaults),
            environment: LSPEnvironment(capture: { _ in
                captures.increment()
                return ["PATH": dir.path]
            }),
            notificationCenter: NotificationCenter()
        )

        model.refreshIfNeeded()
        try await Self.waitUntil { model.resolutions["go"] == .found(fakeGopls) }
        #expect(captures.value == 1)

        // Switching away and returning to Language Servers keeps cached resolutions without re-probing.
        model.refreshIfNeeded()
        #expect(model.resolutions["go"] == .found(fakeGopls))
        try await Task.sleep(for: .milliseconds(50))
        #expect(captures.value == 1)

        // Explicit Refresh / Check Again re-captures the login shell environment and re-probes.
        model.checkAgain()
        #expect(model.resolutions["go"] == .checking)
        try await Self.waitUntil { model.resolutions["go"] == .found(fakeGopls) }
        #expect(captures.value == 2)
    }

    @Test @MainActor func resetAllClearsAllOverridesAndDismissals() throws {
        let defaults = try Self.scratchDefaults()
        let dismissals = LSPHintDismissals(defaults: defaults)
        let model = Self.model(defaults: defaults, dismissals: dismissals)
        #expect(!model.hasCustomizations)

        model.setCommandLine("/opt/rust-analyzer", id: "rust")
        model.setEnabled(false, id: "go")
        dismissals.dismiss("python")
        #expect(model.hasCustomizations)

        model.resetAll()
        #expect(!model.hasCustomizations)
        #expect(LSPConfigStore.loadOverrides(defaults: defaults).isEmpty)
        #expect(!dismissals.isDismissed("python"))
    }

    // MARK: - Hint text

    @Test func installHintsAreInTheRegistry() {
        let hints = Dictionary(uniqueKeysWithValues: LSPRegistry.builtIn.servers.map { ($0.id, $0.installHint) })
        #expect(hints["python"]?.contains("npm i -g basedpyright") == true)
        #expect(hints["typescript"] == "npm i -g typescript typescript-language-server")
        #expect(hints["go"] == "go install golang.org/x/tools/gopls@latest")
        #expect(hints["rust"] == "rustup component add rust-analyzer")
        #expect(hints["swift"]?.contains("Xcode") == true)
        #expect(hints["c"]?.contains("brew install llvm") == true)
        #expect(hints.values.allSatisfy { !$0.isEmpty })
    }

    @Test func editorMessageFollowsStatus() throws {
        let go = try #require(LSPRegistry.builtIn.server(id: "go"))
        #expect(LSPHint.editorMessage(for: go, status: .unavailable(.notInstalled(["gopls"])))
            == "Go language server not found — go install golang.org/x/tools/gopls@latest")
        #expect(LSPHint.editorMessage(for: go, status: .crashed("exit 2"))?.contains("crashed (exit 2)") == true)
        #expect(LSPHint.editorMessage(for: go, status: .failed("exit 2"))?.contains("repeated failures") == true)
        #expect(LSPHint.editorMessage(for: go, status: .unavailable(.disabled)) == nil)
        #expect(LSPHint.editorMessage(for: go, status: .pausedUntrusted(scopePath: "/tmp/repo")) == nil)
        #expect(LSPHint.editorMessage(for: go, status: .starting) == nil)
        #expect(LSPHint.editorMessage(for: go, status: .running(serverName: "gopls")) == nil)
        #expect(LSPHint.editorMessage(for: go, status: nil) == nil)

        // A user command that doesn't resolve points back at Settings, not at an installer.
        let custom = LSPRegistry.builtIn
            .applying([LSPServerOverride(id: "go", command: LSPCommand("/opt/gopls"))])
            .server(id: "go")!
        #expect(LSPHint.editorMessage(for: custom, status: .unavailable(.notInstalled(["/opt/gopls"])))
            == "/opt/gopls not found — check the command in Settings")
        #expect(LSPHint.retryTitle(for: .unavailable(.notInstalled(["gopls"]))) == "Re-check")
        #expect(LSPHint.retryTitle(for: .crashed("exit 2")) == "Retry")
        #expect(LSPHint.retryTitle(for: .failed("exit 2")) == "Retry")
        #expect(LSPHint.retryTitle(for: .pausedUntrusted(scopePath: "/tmp/repo")) == nil)
        #expect(LSPHint.retryTitle(for: .running(serverName: "gopls")) == nil)
        #expect(LSPHint.retryTitle(for: .unavailable(.disabled)) == nil)
    }

    @Test func commandLineRoundTripsTildeAndQuotedArguments() {
        let tilde = LSPCommand("~/.local/bin/gopls", ["-rpc.trace"])
        #expect(tilde.commandLine == "~/.local/bin/gopls -rpc.trace")
        #expect(LSPCommand.parse(tilde.commandLine) == tilde)

        let spaced = LSPCommand("/Applications/My Tools/lsp", ["--config", "a b'c"])
        #expect(LSPCommand.parse(spaced.commandLine) == spaced)
    }

    @Test func settingsStatusDescribesResolution() throws {
        let rust = try #require(LSPRegistry.builtIn.server(id: "rust"))
        #expect(LSPHint.settingsStatus(for: rust, resolution: nil) == "Checking…")
        #expect(LSPHint.settingsStatus(for: rust, resolution: .found("/usr/local/bin/rust-analyzer"))
            == "Using /usr/local/bin/rust-analyzer")
        #expect(LSPHint.settingsStatus(for: rust, resolution: .unavailable(.disabled)) == "Off")
        #expect(LSPHint.settingsStatus(for: rust, resolution: .unavailable(.notInstalled(["rust-analyzer"])))
            == "Not found (rust-analyzer) — rustup component add rust-analyzer")
    }

    // MARK: - direnv

    @Test func direnvExportMergesOverEnvironment() {
        let env = ["PATH": "/usr/bin", "KEEP": "1", "DROP": "x"]
        let json = Data(#"{"PATH":"/proj/.venv/bin:/usr/bin","NEW":"y","DROP":null,"ODD":3}"#.utf8)
        #expect(LSPEnvironment.mergingDirenvExport(json, into: env) == [
            "PATH": "/proj/.venv/bin:/usr/bin", "KEEP": "1", "NEW": "y",
        ])
        // No .envrc (empty output), a blocked one, or garbage: unchanged.
        #expect(LSPEnvironment.mergingDirenvExport(Data(), into: env) == env)
        #expect(LSPEnvironment.mergingDirenvExport(Data("not json".utf8), into: env) == env)
        #expect(LSPEnvironment.mergingDirenvExport(Data("[1]".utf8), into: env) == env)
    }

    @Test func withDirenvRunsDirenvFromCapturedPath() throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // A stand-in direnv that checks it was asked for `export json` in the directory.
        // Uses shell parameter expansion instead of `basename` since PATH only has `dir`.
        _ = try Self.writeExecutable(
            "direnv", in: dir,
            script: #"[ "$1 $2" = "export json" ] && printf '{"FROM_DIRENV":"%s"}' "${PWD##*/}""#
        )
        let env = ["PATH": dir.path]
        let merged = LSPEnvironment.withDirenv(env, in: dir.path)
        #expect(merged["FROM_DIRENV"] == dir.lastPathComponent)
        #expect(merged["PATH"] == dir.path)

        // No direnv on PATH (or in the fallback directories under test): unchanged.
        let empty = dir.appendingPathComponent("empty").path
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        let without = ["PATH": empty]
        if ExternalEditor.resolveExecutable("direnv", environment: without) == nil {
            #expect(LSPEnvironment.withDirenv(without, in: dir.path) == without)
        }
    }

    // MARK: - Re-check

    @Test func recheckIsDueAfterInterval() {
        let since = Date(timeIntervalSince1970: 1000)
        #expect(!LSPManager.isRecheckDue(notInstalledSince: nil, interval: 10, now: since))
        #expect(!LSPManager.isRecheckDue(notInstalledSince: since, interval: 10, now: since.addingTimeInterval(9)))
        #expect(LSPManager.isRecheckDue(notInstalledSince: since, interval: 10, now: since.addingTimeInterval(10)))
    }

    @Test @MainActor func recheckFindsAServerInstalledLater() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let captures = LSPCounter()
        let config = LSPServerConfig(
            id: "fake", displayName: "Fake", languageIDsByExtension: ["fakelang": "fake"],
            commands: [LSPCommand("pcode-fake-language-server")], rootMarkers: []
        )
        let manager = LSPManager(
            sessionDirectory: dir.path,
            registry: LSPRegistry(servers: [config]),
            environment: LSPEnvironment(capture: { _ in
                captures.increment()
                return ["PATH": dir.path]
            }),
            folderTrust: .alwaysTrustedForTesting()
        )
        defer { manager.reloadRegistry(LSPRegistry(servers: [])) }
        manager.recheckInterval = 3600
        let path = dir.appendingPathComponent("a.fakelang").path
        let missing = LSPServerStatus.unavailable(.notInstalled(["pcode-fake-language-server"]))
        manager.syncOpenBuffers([LSPTests.buffer(path: path, text: "x")])
        try await Self.waitUntil { manager.status(forPath: path) == missing }
        #expect(captures.value == 1)

        // Installed, but the verdict is fresh: nothing happens yet.
        _ = try Self.writeExecutable("pcode-fake-language-server", in: dir, script: "exit 0")
        manager.recheckMissingServers()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(manager.status(forPath: path) == missing)
        #expect(captures.value == 1)

        // Once it's stale, the next check re-reads the environment and finds the server
        // (this stand-in exits at once, so it ends up crashed rather than running).
        manager.recheckInterval = 0
        manager.recheckMissingServers()
        try await Self.waitUntil { manager.status(forPath: path) != missing }
        #expect(captures.value == 2)
    }

    @Test @MainActor func retryServerAndSettingsCheckAgainBypassInterval() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = LSPServerConfig(
            id: "fake", displayName: "Fake", languageIDsByExtension: ["fakelang": "fake"],
            commands: [LSPCommand("pcode-fake-language-server")], rootMarkers: []
        )
        let missing = LSPServerStatus.unavailable(.notInstalled(["pcode-fake-language-server"]))
        let path = dir.appendingPathComponent("a.fakelang").path

        // 1. Explicit retry from the hint strip bypasses recheckInterval and re-captures env.
        let retryCaptures = LSPCounter()
        let retryManager = LSPManager(
            sessionDirectory: dir.path,
            registry: LSPRegistry(servers: [config]),
            environment: LSPEnvironment(capture: { _ in
                retryCaptures.increment()
                return ["PATH": dir.path]
            }),
            folderTrust: .alwaysTrustedForTesting(),
            notificationCenter: NotificationCenter()
        )
        defer { retryManager.reloadRegistry(LSPRegistry(servers: [])) }
        retryManager.recheckInterval = 3600
        retryManager.syncOpenBuffers([LSPTests.buffer(path: path, text: "x")])
        try await Self.waitUntil { retryManager.status(forPath: path) == missing }
        #expect(retryCaptures.value == 1)

        // 2. Settings > Check Again notifies open managers to re-check missing servers too.
        let checkCaptures = LSPCounter()
        let center = NotificationCenter()
        let checkManager = LSPManager(
            sessionDirectory: dir.path,
            registry: LSPRegistry(servers: [config]),
            environment: LSPEnvironment(capture: { _ in
                checkCaptures.increment()
                return ["PATH": dir.path]
            }),
            folderTrust: .alwaysTrustedForTesting(),
            notificationCenter: center
        )
        defer { checkManager.reloadRegistry(LSPRegistry(servers: [])) }
        checkManager.recheckInterval = 3600
        checkManager.syncOpenBuffers([LSPTests.buffer(path: path, text: "x")])
        try await Self.waitUntil { checkManager.status(forPath: path) == missing }
        #expect(checkCaptures.value == 1)

        _ = try Self.writeExecutable("pcode-fake-language-server", in: dir, script: "exit 0")

        retryManager.retryServer(forPath: path)
        #expect(retryManager.status(forPath: path) == .starting)
        try await Self.waitUntil {
            let status = retryManager.status(forPath: path)
            return status != missing && status != .starting
        }
        #expect(retryCaptures.value == 2)

        let settings = LSPSettingsModel(
            defaults: try Self.scratchDefaults(),
            dismissals: LSPHintDismissals(defaults: try Self.scratchDefaults()),
            environment: LSPEnvironment(capture: { _ in ["PATH": dir.path] }),
            notificationCenter: center
        )
        settings.checkAgain()
        try await Self.waitUntil {
            let status = checkManager.status(forPath: path)
            return status != missing && status != .starting
        }
        #expect(checkCaptures.value == 2)
    }

    /// The connection's output ends while a request is being written, and then the write fails.
    /// The session fails the request for each, and failing it twice crashes the app.
    @Test(arguments: [true, false]) func aRequestToADyingServerFailsOnce(endsFirst: Bool) async throws {
        let (output, end) = AsyncStream<Data>.makeStream()
        let gate = LSPChannelGate()
        gate.onClose { end.finish() }
        let channel = DataChannel(
            writeHandler: { _ in
                try await gate.write {
                    if endsFirst {
                        gate.close()
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    throw POSIXError(.EPIPE)
                }
            }, dataSequence: output)
        let session = JSONRPCSession(channel: channel)
        await #expect(throws: (any Error).self) {
            try await gate.request { _ = try await session.sendDataRequest("hi", method: "initialize") }
        }
        // A second failure would come now.
        try await Task.sleep(for: .milliseconds(100))
        // Nor does one start once the server is gone, which the session would fail twice too.
        await #expect(throws: LSPClientError.notRunning) { try await gate.request {} }
    }

    /// A server that prints an error where messages belong ends the framing for good, without a
    /// word to anyone. Its request fails when it exits, not after the time limit.
    @Test func aServerThatPrintsAnErrorFailsItsRequestAsItExits() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = try Self.writeExecutable("server", in: dir, script: "echo 'Traceback: no such module'; echo; read line; exit 1")
        let client = LSPClient(
            key: LSPServerKey(serverID: "chatty", root: dir.path),
            launch: LSPLaunch(
                executablePath: server, arguments: [], environment: ["PATH": "/usr/bin:/bin"], workingDirectory: dir.path),
            onExit: { _, _ in })
        let started = Date()
        await #expect(throws: (any Error).self) { _ = try await client.start() }
        #expect(Date().timeIntervalSince(started) < 30)
    }

    /// One that has started keeps the connection's output open until it is written.
    @Test func theOutputEndsAfterRequestsOnTheirWay() async throws {
        let gate = LSPChannelGate(), ended = LSPCounter()
        gate.onClose { ended.increment() }
        try await gate.request {
            gate.close()
            #expect(ended.value == 0)
            // As the session does, in a task of its own.
            try await Task { try await gate.write { #expect(ended.value == 1) } }.value
        }
        #expect(ended.value == 1)
    }

    // MARK: - Helpers

    @MainActor
    static func model(
        defaults: UserDefaults, dismissals: LSPHintDismissals? = nil, path: String = "/nonexistent"
    ) -> LSPSettingsModel {
        LSPSettingsModel(
            defaults: defaults,
            dismissals: dismissals ?? LSPHintDismissals(defaults: defaults),
            environment: LSPEnvironment(capture: { _ in ["PATH": path] }),
            notificationCenter: NotificationCenter()
        )
    }

    static func scratchDefaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "pcode-lsp-settings-tests-\(UUID().uuidString)"))
    }

    static func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-lsp-settings-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    static func writeExecutable(_ name: String, in dir: URL, script: String = "exit 0") throws -> String {
        let url = dir.appendingPathComponent(name)
        try "#!/bin/sh\n\(script)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    @MainActor
    static func waitUntil(seconds: Double = 10, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline {
                Issue.record("timed out waiting")
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

/// A thread-safe counter for `@Sendable` test callbacks.
final class LSPCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
