import Foundation
import Testing
@testable import Ghostty

/// Language-server settings, editor hints, direnv and the "not installed" re-check.
struct PCodeLSPSettingsTests {
    // MARK: - Settings model

    @Test @MainActor func settingsModelRoundTripsOverrides() throws {
        let defaults = try Self.scratchDefaults()
        let model = Self.model(defaults: defaults)
        #expect(model.commandLine(for: "python").isEmpty)
        #expect(!model.canReset(id: "python"))

        model.setCommandLine("  pylsp --verbose ", id: "python")
        model.setEnabled(false, id: "go")
        #expect(PCodeLSPConfigStore.loadOverrides(defaults: defaults) == [
            PCodeLSPServerOverride(id: "python", command: PCodeLSPCommand("pylsp", ["--verbose"])),
            PCodeLSPServerOverride(id: "go", isEnabled: false),
        ])
        #expect(model.registry.server(id: "python")?.commands == [PCodeLSPCommand("pylsp", ["--verbose"])])
        #expect(model.registry.server(id: "go")?.isEnabled == false)

        // A fresh model (Settings reopened) reads the saved values back.
        let reopened = Self.model(defaults: defaults)
        #expect(reopened.commandLine(for: "python") == "pylsp --verbose")
        #expect(reopened.canReset(id: "go"))

        // Re-enabling matches the built-in value, so the override goes away; an empty
        // command means auto-detect again.
        reopened.setEnabled(true, id: "go")
        reopened.setCommandLine("", id: "python")
        #expect(PCodeLSPConfigStore.loadOverrides(defaults: defaults).isEmpty)
    }

    @Test @MainActor func resetClearsOverrideAndDismissedHint() throws {
        let defaults = try Self.scratchDefaults()
        let dismissals = PCodeLSPHintDismissals(defaults: defaults)
        let model = Self.model(defaults: defaults, dismissals: dismissals)
        model.setCommandLine("/opt/rust-analyzer", id: "rust")
        dismissals.dismiss("rust")
        dismissals.dismiss("go")
        #expect(model.canReset(id: "go"))

        model.reset(id: "rust")
        #expect(PCodeLSPConfigStore.loadOverrides(defaults: defaults).isEmpty)
        #expect(!dismissals.isDismissed("rust"))
        #expect(dismissals.isDismissed("go"))
        #expect(!model.canReset(id: "rust"))
    }

    @Test @MainActor func dismissalsPersistPerServer() throws {
        let defaults = try Self.scratchDefaults()
        PCodeLSPHintDismissals(defaults: defaults).dismiss("python")
        let reloaded = PCodeLSPHintDismissals(defaults: defaults)
        #expect(reloaded.isDismissed("python"))
        #expect(!reloaded.isDismissed("go"))
        reloaded.restore("python")
        #expect(!PCodeLSPHintDismissals(defaults: defaults).isDismissed("python"))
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

    // MARK: - Hint text

    @Test func installHintsAreInTheRegistry() {
        let hints = Dictionary(uniqueKeysWithValues: PCodeLSPRegistry.builtIn.servers.map { ($0.id, $0.installHint) })
        #expect(hints["python"]?.contains("npm i -g basedpyright") == true)
        #expect(hints["typescript"] == "npm i -g typescript typescript-language-server")
        #expect(hints["go"] == "go install golang.org/x/tools/gopls@latest")
        #expect(hints["rust"] == "rustup component add rust-analyzer")
        #expect(hints["swift"]?.contains("Xcode") == true)
        #expect(hints["c"]?.contains("brew install llvm") == true)
        #expect(hints.values.allSatisfy { !$0.isEmpty })
    }

    @Test func editorMessageFollowsStatus() throws {
        let go = try #require(PCodeLSPRegistry.builtIn.server(id: "go"))
        #expect(PCodeLSPHint.editorMessage(for: go, status: .unavailable(.notInstalled(["gopls"])))
            == "Go language server not found — go install golang.org/x/tools/gopls@latest")
        #expect(PCodeLSPHint.editorMessage(for: go, status: .crashed("exit 2"))?.contains("crashed (exit 2)") == true)
        #expect(PCodeLSPHint.editorMessage(for: go, status: .failed("exit 2"))?.contains("repeated failures") == true)
        #expect(PCodeLSPHint.editorMessage(for: go, status: .unavailable(.disabled)) == nil)
        #expect(PCodeLSPHint.editorMessage(for: go, status: .pausedUntrusted(scopePath: "/tmp/repo")) == nil)
        #expect(PCodeLSPHint.editorMessage(for: go, status: .starting) == nil)
        #expect(PCodeLSPHint.editorMessage(for: go, status: .running(serverName: "gopls")) == nil)
        #expect(PCodeLSPHint.editorMessage(for: go, status: nil) == nil)

        // A user command that doesn't resolve points back at Settings, not at an installer.
        let custom = PCodeLSPRegistry.builtIn
            .applying([PCodeLSPServerOverride(id: "go", command: PCodeLSPCommand("/opt/gopls"))])
            .server(id: "go")!
        #expect(PCodeLSPHint.editorMessage(for: custom, status: .unavailable(.notInstalled(["/opt/gopls"])))
            == "/opt/gopls not found — check the command in Settings")
        #expect(PCodeLSPHint.retryTitle(for: .unavailable(.notInstalled(["gopls"]))) == "Re-check")
        #expect(PCodeLSPHint.retryTitle(for: .crashed("exit 2")) == "Retry")
        #expect(PCodeLSPHint.retryTitle(for: .failed("exit 2")) == "Retry")
        #expect(PCodeLSPHint.retryTitle(for: .pausedUntrusted(scopePath: "/tmp/repo")) == nil)
        #expect(PCodeLSPHint.retryTitle(for: .running(serverName: "gopls")) == nil)
        #expect(PCodeLSPHint.retryTitle(for: .unavailable(.disabled)) == nil)
    }

    @Test func commandLineRoundTripsTildeAndQuotedArguments() {
        let tilde = PCodeLSPCommand("~/.local/bin/gopls", ["-rpc.trace"])
        #expect(tilde.commandLine == "~/.local/bin/gopls -rpc.trace")
        #expect(PCodeLSPCommand.parse(tilde.commandLine) == tilde)

        let spaced = PCodeLSPCommand("/Applications/My Tools/lsp", ["--config", "a b'c"])
        #expect(PCodeLSPCommand.parse(spaced.commandLine) == spaced)
    }

    @Test func settingsStatusDescribesResolution() throws {
        let rust = try #require(PCodeLSPRegistry.builtIn.server(id: "rust"))
        #expect(PCodeLSPHint.settingsStatus(for: rust, resolution: nil) == "Checking…")
        #expect(PCodeLSPHint.settingsStatus(for: rust, resolution: .found("/usr/local/bin/rust-analyzer"))
            == "Using /usr/local/bin/rust-analyzer")
        #expect(PCodeLSPHint.settingsStatus(for: rust, resolution: .unavailable(.disabled)) == "Off")
        #expect(PCodeLSPHint.settingsStatus(for: rust, resolution: .unavailable(.notInstalled(["rust-analyzer"])))
            == "Not found (rust-analyzer) — rustup component add rust-analyzer")
    }

    // MARK: - direnv

    @Test func direnvExportMergesOverEnvironment() {
        let env = ["PATH": "/usr/bin", "KEEP": "1", "DROP": "x"]
        let json = Data(#"{"PATH":"/proj/.venv/bin:/usr/bin","NEW":"y","DROP":null,"ODD":3}"#.utf8)
        #expect(PCodeLSPEnvironment.mergingDirenvExport(json, into: env) == [
            "PATH": "/proj/.venv/bin:/usr/bin", "KEEP": "1", "NEW": "y",
        ])
        // No .envrc (empty output), a blocked one, or garbage: unchanged.
        #expect(PCodeLSPEnvironment.mergingDirenvExport(Data(), into: env) == env)
        #expect(PCodeLSPEnvironment.mergingDirenvExport(Data("not json".utf8), into: env) == env)
        #expect(PCodeLSPEnvironment.mergingDirenvExport(Data("[1]".utf8), into: env) == env)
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
        let merged = PCodeLSPEnvironment.withDirenv(env, in: dir.path)
        #expect(merged["FROM_DIRENV"] == dir.lastPathComponent)
        #expect(merged["PATH"] == dir.path)

        // No direnv on PATH (or in the fallback directories under test): unchanged.
        let empty = dir.appendingPathComponent("empty").path
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        let without = ["PATH": empty]
        if PCodeExternalEditor.resolveExecutable("direnv", environment: without) == nil {
            #expect(PCodeLSPEnvironment.withDirenv(without, in: dir.path) == without)
        }
    }

    // MARK: - Re-check

    @Test func recheckIsDueAfterInterval() {
        let since = Date(timeIntervalSince1970: 1000)
        #expect(!PCodeLSPManager.isRecheckDue(notInstalledSince: nil, interval: 10, now: since))
        #expect(!PCodeLSPManager.isRecheckDue(notInstalledSince: since, interval: 10, now: since.addingTimeInterval(9)))
        #expect(PCodeLSPManager.isRecheckDue(notInstalledSince: since, interval: 10, now: since.addingTimeInterval(10)))
    }

    @Test @MainActor func recheckFindsAServerInstalledLater() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let captures = PCodeLSPCounter()
        let config = PCodeLSPServerConfig(
            id: "fake", displayName: "Fake", languageIDsByExtension: ["fakelang": "fake"],
            commands: [PCodeLSPCommand("pcode-fake-language-server")], rootMarkers: []
        )
        let manager = PCodeLSPManager(
            sessionDirectory: dir.path,
            registry: PCodeLSPRegistry(servers: [config]),
            environment: PCodeLSPEnvironment(capture: { _ in
                captures.increment()
                return ["PATH": dir.path]
            }),
            folderTrust: .alwaysTrustedForTesting()
        )
        defer { manager.reloadRegistry(PCodeLSPRegistry(servers: [])) }
        manager.recheckInterval = 3600
        let path = dir.appendingPathComponent("a.fakelang").path
        let missing = PCodeLSPServerStatus.unavailable(.notInstalled(["pcode-fake-language-server"]))
        manager.syncOpenBuffers([PCodeLSPTests.buffer(path: path, text: "x")])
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
        let config = PCodeLSPServerConfig(
            id: "fake", displayName: "Fake", languageIDsByExtension: ["fakelang": "fake"],
            commands: [PCodeLSPCommand("pcode-fake-language-server")], rootMarkers: []
        )
        let missing = PCodeLSPServerStatus.unavailable(.notInstalled(["pcode-fake-language-server"]))
        let path = dir.appendingPathComponent("a.fakelang").path

        // 1. Explicit retry from the hint strip bypasses recheckInterval and re-captures env.
        let retryCaptures = PCodeLSPCounter()
        let retryManager = PCodeLSPManager(
            sessionDirectory: dir.path,
            registry: PCodeLSPRegistry(servers: [config]),
            environment: PCodeLSPEnvironment(capture: { _ in
                retryCaptures.increment()
                return ["PATH": dir.path]
            }),
            folderTrust: .alwaysTrustedForTesting(),
            notificationCenter: NotificationCenter()
        )
        defer { retryManager.reloadRegistry(PCodeLSPRegistry(servers: [])) }
        retryManager.recheckInterval = 3600
        retryManager.syncOpenBuffers([PCodeLSPTests.buffer(path: path, text: "x")])
        try await Self.waitUntil { retryManager.status(forPath: path) == missing }
        #expect(retryCaptures.value == 1)

        // 2. Settings > Check Again notifies open managers to re-check missing servers too.
        let checkCaptures = PCodeLSPCounter()
        let center = NotificationCenter()
        let checkManager = PCodeLSPManager(
            sessionDirectory: dir.path,
            registry: PCodeLSPRegistry(servers: [config]),
            environment: PCodeLSPEnvironment(capture: { _ in
                checkCaptures.increment()
                return ["PATH": dir.path]
            }),
            folderTrust: .alwaysTrustedForTesting(),
            notificationCenter: center
        )
        defer { checkManager.reloadRegistry(PCodeLSPRegistry(servers: [])) }
        checkManager.recheckInterval = 3600
        checkManager.syncOpenBuffers([PCodeLSPTests.buffer(path: path, text: "x")])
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

        let settings = PCodeLSPSettingsModel(
            defaults: try Self.scratchDefaults(),
            dismissals: PCodeLSPHintDismissals(defaults: try Self.scratchDefaults()),
            environment: PCodeLSPEnvironment(capture: { _ in ["PATH": dir.path] }),
            notificationCenter: center
        )
        settings.checkAgain()
        try await Self.waitUntil {
            let status = checkManager.status(forPath: path)
            return status != missing && status != .starting
        }
        #expect(checkCaptures.value == 2)
    }

    // MARK: - Helpers

    @MainActor
    static func model(
        defaults: UserDefaults, dismissals: PCodeLSPHintDismissals? = nil, path: String = "/nonexistent"
    ) -> PCodeLSPSettingsModel {
        PCodeLSPSettingsModel(
            defaults: defaults,
            dismissals: dismissals ?? PCodeLSPHintDismissals(defaults: defaults),
            environment: PCodeLSPEnvironment(capture: { _ in ["PATH": path] }),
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
final class PCodeLSPCounter: @unchecked Sendable {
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
