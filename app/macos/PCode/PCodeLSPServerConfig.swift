import Foundation
import os

/// Shared logger for the editor's language-server support.
enum PCodeLSPLog {
    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.pcode.terminal", category: "lsp")
}

/// One way to launch a language server: an executable (bare name looked up on the
/// workspace's login-shell `PATH`, or an absolute path) plus its arguments.
struct PCodeLSPCommand: Codable, Equatable, Hashable, Sendable {
    var executable: String
    var arguments: [String]
    /// Resolve the executable with `xcrun --find` (Xcode toolchain tools such as
    /// `sourcekit-lsp`) instead of `PATH`.
    var resolveWithXcrun: Bool

    init(_ executable: String, _ arguments: [String] = [], resolveWithXcrun: Bool = false) {
        self.executable = executable
        self.arguments = arguments
        self.resolveWithXcrun = resolveWithXcrun
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        executable = try container.decode(String.self, forKey: .executable)
        arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? []
        resolveWithXcrun = try container.decodeIfPresent(Bool.self, forKey: .resolveWithXcrun) ?? false
    }

    /// Splits a user-typed command line (`"pyright-langserver --stdio"`) into a command.
    static func parse(_ commandLine: String) -> PCodeLSPCommand? {
        let parts = PCodeExternalEditor.splitCommand(commandLine)
        guard let first = parts.first, !first.isEmpty else { return nil }
        return PCodeLSPCommand(first, Array(parts.dropFirst()))
    }

    /// The command as a user would type it; `parse` reads it back. Quotes only the
    /// words that need it.
    var commandLine: String {
        ([executable] + arguments).map { word in
            let plain = !word.isEmpty && word.allSatisfy { $0.isLetter || $0.isNumber || "-_./=:@+,%~".contains($0) }
            return plain ? word : PCode.shellQuoted(word)
        }.joined(separator: " ")
    }
}

/// A language server the Files editor can use: what it serves (file extensions and the
/// LSP `languageId` for each), how to launch it, and how to find a file's project root.
///
/// Plain value type so settings can override it (see `PCodeLSPServerOverride`).
struct PCodeLSPServerConfig: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// Stable identifier, also the settings key (`"python"`, `"typescript"`, ...).
    var id: String
    var displayName: String
    /// Lowercased file extension (no dot) to the LSP `languageId` sent in `didOpen`.
    var languageIDsByExtension: [String: String]
    /// Launch candidates, tried in order; the first that resolves wins.
    var commands: [PCodeLSPCommand]
    /// Files or directories whose presence marks a project root, nearest first.
    var rootMarkers: [String]
    var isEnabled: Bool = true
    /// How to install the server, shown when it isn't found (settings, editor hint).
    var installHint: String = ""

    func languageID(forPath path: String) -> String? {
        languageIDsByExtension[(path as NSString).pathExtension.lowercased()]
    }
}

/// A user override for one built-in server, keyed by `PCodeLSPServerConfig.id`. `nil`
/// fields keep the built-in value. A settings UI writes these with `PCodeLSPConfigStore`.
struct PCodeLSPServerOverride: Codable, Equatable, Sendable {
    var id: String
    var isEnabled: Bool?
    /// Replaces the built-in launch candidates with this single command.
    var command: PCodeLSPCommand?

    init(id: String, isEnabled: Bool? = nil, command: PCodeLSPCommand? = nil) {
        self.id = id
        self.isEnabled = isEnabled
        self.command = command
    }

    /// Changes nothing: dropped from the saved list.
    var isEmpty: Bool { isEnabled == nil && command == nil }
}

/// Edits to a saved override list, as the settings UI makes them. Each keeps at most one
/// override per id, records only what differs from the built-in server, and drops
/// overrides left empty.
enum PCodeLSPOverrideEdits {
    static func setEnabled(
        _ enabled: Bool, id: String, in overrides: [PCodeLSPServerOverride],
        builtIn: PCodeLSPRegistry = .builtIn
    ) -> [PCodeLSPServerOverride] {
        let builtInEnabled = builtIn.server(id: id)?.isEnabled ?? true
        return update(id: id, in: overrides) { $0.isEnabled = enabled == builtInEnabled ? nil : enabled }
    }

    /// `commandLine` empty (or blank) means auto-detect from the built-in candidates.
    static func setCommandLine(
        _ commandLine: String, id: String, in overrides: [PCodeLSPServerOverride]
    ) -> [PCodeLSPServerOverride] {
        update(id: id, in: overrides) { $0.command = PCodeLSPCommand.parse(commandLine) }
    }

    static func reset(id: String, in overrides: [PCodeLSPServerOverride]) -> [PCodeLSPServerOverride] {
        overrides.filter { $0.id != id }
    }

    private static func update(
        id: String, in overrides: [PCodeLSPServerOverride], _ change: (inout PCodeLSPServerOverride) -> Void
    ) -> [PCodeLSPServerOverride] {
        var result = overrides
        let index = result.firstIndex { $0.id == id }
        var override = index.map { result[$0] } ?? PCodeLSPServerOverride(id: id)
        change(&override)
        switch (index, override.isEmpty) {
        case (let i?, true): result.remove(at: i)
        case (let i?, false): result[i] = override
        case (nil, false): result.append(override)
        case (nil, true): break
        }
        return result
    }
}

/// The set of language servers the editor knows about.
struct PCodeLSPRegistry: Equatable, Sendable {
    var servers: [PCodeLSPServerConfig]

    func server(id: String) -> PCodeLSPServerConfig? {
        servers.first { $0.id == id }
    }

    /// The server for a file, by extension, whether or not it is enabled.
    func server(forPath path: String) -> PCodeLSPServerConfig? {
        let ext = (path as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        return servers.first { $0.languageIDsByExtension[ext] != nil }
    }

    /// The registry with user overrides applied. Unknown ids are ignored.
    func applying(_ overrides: [PCodeLSPServerOverride]) -> PCodeLSPRegistry {
        var copy = self
        for override in overrides {
            guard let idx = copy.servers.firstIndex(where: { $0.id == override.id }) else { continue }
            if let enabled = override.isEnabled {
                copy.servers[idx].isEnabled = enabled
            }
            if let command = override.command, !command.executable.isEmpty {
                copy.servers[idx].commands = [command]
            }
        }
        return copy
    }

    static let builtIn = PCodeLSPRegistry(servers: [
        PCodeLSPServerConfig(
            id: "python",
            displayName: "Python",
            languageIDsByExtension: ["py": "python", "pyi": "python"],
            commands: [
                PCodeLSPCommand("basedpyright-langserver", ["--stdio"]),
                PCodeLSPCommand("pyright-langserver", ["--stdio"]),
            ],
            rootMarkers: ["pyproject.toml", "pyrightconfig.json", "setup.py", "setup.cfg", "requirements.txt", ".git"],
            installHint: "npm i -g basedpyright, or pipx install basedpyright (pyright also works)"
        ),
        PCodeLSPServerConfig(
            id: "typescript",
            displayName: "TypeScript/JavaScript",
            languageIDsByExtension: [
                "ts": "typescript", "mts": "typescript", "cts": "typescript",
                "tsx": "typescriptreact",
                "js": "javascript", "mjs": "javascript", "cjs": "javascript",
                "jsx": "javascriptreact",
            ],
            commands: [PCodeLSPCommand("typescript-language-server", ["--stdio"])],
            rootMarkers: ["tsconfig.json", "jsconfig.json", "package.json", ".git"],
            installHint: "npm i -g typescript typescript-language-server"
        ),
        PCodeLSPServerConfig(
            id: "go",
            displayName: "Go",
            languageIDsByExtension: ["go": "go"],
            commands: [PCodeLSPCommand("gopls")],
            rootMarkers: ["go.work", "go.mod", ".git"],
            installHint: "go install golang.org/x/tools/gopls@latest"
        ),
        PCodeLSPServerConfig(
            id: "rust",
            displayName: "Rust",
            languageIDsByExtension: ["rs": "rust"],
            commands: [PCodeLSPCommand("rust-analyzer")],
            rootMarkers: ["Cargo.toml", ".git"],
            installHint: "rustup component add rust-analyzer"
        ),
        PCodeLSPServerConfig(
            id: "swift",
            displayName: "Swift",
            languageIDsByExtension: ["swift": "swift"],
            commands: [
                PCodeLSPCommand("sourcekit-lsp"),
                PCodeLSPCommand("sourcekit-lsp", resolveWithXcrun: true),
            ],
            rootMarkers: ["Package.swift", "buildServer.json", "compile_commands.json", ".git"],
            installHint: "Ships with Xcode, or xcode-select --install for the command line tools"
        ),
        PCodeLSPServerConfig(
            id: "c",
            displayName: "C/C++/Objective-C",
            languageIDsByExtension: [
                "c": "c", "h": "c",
                "cc": "cpp", "cpp": "cpp", "cxx": "cpp", "hpp": "cpp", "hh": "cpp", "hxx": "cpp",
                "m": "objective-c", "mm": "objective-cpp",
            ],
            commands: [PCodeLSPCommand("clangd")],
            rootMarkers: ["compile_commands.json", "compile_flags.txt", ".clangd", ".git"],
            installHint: "xcode-select --install (Xcode's clangd), or brew install llvm and put its bin on PATH"
        ),
    ])
}

/// Where user overrides live, and the one place the registry is assembled from them.
///
/// The settings seam: a settings UI calls `saveOverrides(_:)`, then
/// `PCodeLSPManager.reloadRegistry()` on open managers (or posts
/// `PCodeLSPConfigStore.didChangeNotification`, which managers observe).
enum PCodeLSPConfigStore {
    static let overridesKey = "PCodeLSPServerOverrides"
    static let didChangeNotification = Notification.Name("PCodeLSPConfigDidChange")
    static let recheckNotification = Notification.Name("PCodeLSPRecheckRequested")

    static func loadOverrides(defaults: UserDefaults = .standard) -> [PCodeLSPServerOverride] {
        guard let data = defaults.data(forKey: overridesKey) else { return [] }
        do {
            return try JSONDecoder().decode([PCodeLSPServerOverride].self, from: data)
        } catch {
            PCodeLSPLog.logger.error("unreadable LSP overrides ignored: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    /// Saves and posts `didChangeNotification` on `notificationCenter` (tests pass their
    /// own so live managers elsewhere don't restart).
    static func saveOverrides(
        _ overrides: [PCodeLSPServerOverride],
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        guard let data = try? JSONEncoder().encode(overrides) else { return }
        defaults.set(data, forKey: overridesKey)
        notificationCenter.post(name: didChangeNotification, object: nil)
    }

    static func loadRegistry(defaults: UserDefaults = .standard) -> PCodeLSPRegistry {
        PCodeLSPRegistry.builtIn.applying(loadOverrides(defaults: defaults))
    }
}

/// A resolved launch: absolute executable, arguments and environment.
struct PCodeLSPLaunch: Equatable, Sendable {
    let executablePath: String
    let arguments: [String]
    let environment: [String: String]
    let workingDirectory: String
}

enum PCodeLSPLaunchResolver {
    /// The first of `config.commands` that resolves to an executable, or a reason why none
    /// did. `resolve` finds a bare name on `PATH`; `xcrunFind` runs `xcrun --find`.
    static func resolve(
        _ config: PCodeLSPServerConfig,
        environment: [String: String],
        workingDirectory: String,
        resolve: (String, [String: String]) -> String? = { PCodeExternalEditor.resolveExecutable($0, environment: $1) },
        xcrunFind: (String) -> String? = PCodeLSPLaunchResolver.xcrunFind
    ) -> Result<PCodeLSPLaunch, PCodeLSPUnavailable> {
        guard config.isEnabled else { return .failure(.disabled) }
        for command in config.commands {
            let path = command.resolveWithXcrun ? xcrunFind(command.executable) : resolve(command.executable, environment)
            if let path {
                return .success(PCodeLSPLaunch(
                    executablePath: path,
                    arguments: command.arguments,
                    environment: environment,
                    workingDirectory: workingDirectory
                ))
            }
        }
        let names = config.commands.map(\.executable)
        var unique: [String] = []
        for name in names where !unique.contains(name) { unique.append(name) }
        return .failure(.notInstalled(unique))
    }

    static func xcrunFind(_ tool: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["--find", tool]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty,
              FileManager.default.isExecutableFile(atPath: path)
        else { return nil }
        return path
    }
}

/// Why a language has no server.
enum PCodeLSPUnavailable: Error, Equatable, Sendable {
    case disabled
    case notInstalled([String])

    var message: String {
        switch self {
        case .disabled:
            return "Language server disabled in settings"
        case .notInstalled(let names):
            return "No language server found (looked for \(names.joined(separator: ", ")))"
        }
    }
}

/// A server's state for one language, for status display.
enum PCodeLSPServerStatus: Equatable, Sendable {
    case starting
    case running(serverName: String)
    /// Paused because the workspace folder has not been trusted yet.
    case pausedUntrusted(scopePath: String)
    /// Not installed or disabled; the feature is off for the language.
    case unavailable(PCodeLSPUnavailable)
    /// The server exited unexpectedly; it restarts on the next use.
    case crashed(String)
    /// It failed to start or crashed too often; given up until the registry reloads.
    case failed(String)

    var isUsable: Bool {
        switch self {
        case .starting, .running, .crashed: return true
        case .pausedUntrusted, .unavailable, .failed: return false
        }
    }

    var untrustedScopePath: String? {
        if case .pausedUntrusted(let scopePath) = self { return scopePath }
        return nil
    }
}

/// Finds the project root a server should be launched in for a file.
enum PCodeLSPWorkspaceRoot {
    /// The nearest ancestor of `filePath` holding one of `markers` (earlier markers win
    /// only at the same depth), not walking above the home directory. Falls back to
    /// `sessionDirectory` when the file is inside it, else the file's own directory.
    static func find(
        forFile filePath: String,
        markers: [String],
        sessionDirectory: String,
        homeDirectory: String = NSHomeDirectory(),
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String {
        let fileDir = (filePath as NSString).deletingLastPathComponent
        let home = (homeDirectory as NSString).standardizingPath
        var dir = fileDir
        while !dir.isEmpty, dir != "/", dir != home {
            for marker in markers where fileExists((dir as NSString).appendingPathComponent(marker)) {
                return dir
            }
            dir = (dir as NSString).deletingLastPathComponent
        }
        if !sessionDirectory.isEmpty, isInside(filePath, directory: sessionDirectory) {
            return sessionDirectory
        }
        return fileDir
    }

    static func isInside(_ path: String, directory: String) -> Bool {
        let prefix = directory.hasSuffix("/") ? directory : directory + "/"
        return path.hasPrefix(prefix)
    }
}
