import AppKit
import Combine
import Foundation

// Unified named profiles: folders, AI provider logins, and browser identity.
// Shared with the Python CLI at `<config_dir>/profiles.json` (see `src/pcode/profiles.py`).

/// One named identity: attached folders, AI logins, and browser data store.
struct PCodeProfile: Codable, Equatable, Identifiable, Sendable {
    /// Fixed ID of the built-in Default profile (matches `PCodeBrowserProfile.defaultID`
    /// and `pcode.profiles.DEFAULT_PROFILE_ID`).
    static let defaultID = UUID(uuidString: "00000000-0000-0000-0000-00000000D3FA")!
    static let defaultProfile = PCodeProfile(id: defaultID, name: "Default", directories: [], allowAgent: true)

    var id: UUID
    var name: String
    var directories: [String] = []
    var allowAgent: Bool = true

    var isDefault: Bool { id == Self.defaultID }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case directories
        case allowAgent = "allow_agent"
    }

    init(id: UUID = UUID(), name: String, directories: [String] = [], allowAgent: Bool = true) {
        self.id = id
        self.name = name
        self.directories = directories
        self.allowAgent = allowAgent
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        let rawName = (try container.decodeIfPresent(String.self, forKey: .name) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        name = rawName.isEmpty ? "Profile" : rawName
        directories = (try container.decodeIfPresent([String].self, forKey: .directories) ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        allowAgent = try container.decodeIfPresent(Bool.self, forKey: .allowAgent) ?? true
    }

    var asBrowserProfile: PCodeBrowserProfile {
        PCodeBrowserProfile(id: id, name: name, allowAgent: allowAgent)
    }
}

enum PCodeProfileResolutionSource: Equatable, Sendable {
    case override
    case directory(String)
    case `default`
}

struct PCodeResolvedProfile: Equatable, Sendable {
    let profile: PCodeProfile
    let source: PCodeProfileResolutionSource
}

struct PCodeProfilesConfig: Codable, Equatable, Sendable {
    var profiles: [PCodeProfile] = [.defaultProfile]
    /// Explicit per-project overrides (normalized path -> profile UUID).
    /// May point at `PCodeProfile.defaultID` to opt a repo out of a parent folder rule.
    var projectOverrides: [String: UUID] = [:]

    enum CodingKeys: String, CodingKey {
        case profiles
        case projectOverrides = "project_overrides"
    }

    init(profiles: [PCodeProfile] = [.defaultProfile], projectOverrides: [String: UUID] = [:]) {
        self.profiles = profiles
        self.projectOverrides = projectOverrides
        normalize()
    }

    private struct LossyProfile: Decodable {
        let profile: PCodeProfile?
        init(from decoder: Decoder) throws { profile = try? PCodeProfile(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profiles = (try container.decodeIfPresent([LossyProfile].self, forKey: .profiles) ?? [])
            .compactMap(\.profile)
        projectOverrides = try container.decodeIfPresent([String: UUID].self, forKey: .projectOverrides) ?? [:]
        normalize()
    }

    var defaultProfile: PCodeProfile {
        profiles.first { $0.isDefault } ?? .defaultProfile
    }

    func profile(id: UUID) -> PCodeProfile? {
        profiles.first { $0.id == id }
    }

    mutating func normalize() {
        var seen: Set<UUID> = []
        var cleaned: [PCodeProfile] = []
        for profile in profiles where seen.insert(profile.id).inserted {
            cleaned.append(profile)
        }
        if let index = cleaned.firstIndex(where: \.isDefault) {
            let existing = cleaned.remove(at: index)
            cleaned.insert(existing, at: 0)
        } else {
            cleaned.insert(.defaultProfile, at: 0)
        }
        profiles = cleaned
        let validIDs = Set(cleaned.map(\.id))
        projectOverrides = projectOverrides.filter { !$0.key.isEmpty && validIDs.contains($0.value) }
    }

    /// Explicit override for `projectPath`, if any.
    func overrideID(forPath projectPath: String?) -> UUID? {
        guard let projectPath, !projectPath.isEmpty else { return nil }
        let target = Self.normalizedPath(projectPath)
        if let exact = projectOverrides[projectPath] { return exact }
        if let norm = projectOverrides[target] { return norm }
        for (key, value) in projectOverrides where Self.normalizedPath(key) == target {
            return value
        }
        return nil
    }

    /// What `projectPath` would inherit via folder rules or Default (ignoring any explicit override).
    func inheritedProfile(forPath projectPath: String?) -> PCodeResolvedProfile {
        guard let projectPath, !projectPath.isEmpty else {
            return PCodeResolvedProfile(profile: defaultProfile, source: .default)
        }
        let target = Self.normalizedPath(projectPath)
        let targetComponents = Self.pathComponents(target)

        var bestDepth = -1
        var bestProfile: PCodeProfile?
        var bestDir: String?

        for profile in profiles {
            for rawDir in profile.directories {
                let normDir = Self.normalizedPath(rawDir)
                let dirComponents = Self.pathComponents(normDir)
                let depth = dirComponents.count
                guard depth > bestDepth else { continue }
                if Self.components(targetComponents, areWithin: dirComponents) {
                    bestDepth = depth
                    bestProfile = profile
                    bestDir = rawDir
                }
            }
        }
        if let bestProfile, let bestDir {
            return PCodeResolvedProfile(profile: bestProfile, source: .directory(bestDir))
        }
        return PCodeResolvedProfile(profile: defaultProfile, source: .default)
    }

    /// Resolve the active profile for `projectPath`: explicit override > deepest folder > Default.
    func resolve(forPath projectPath: String?) -> PCodeResolvedProfile {
        if let id = overrideID(forPath: projectPath), let matched = profile(id: id) {
            return PCodeResolvedProfile(profile: matched, source: .override)
        }
        return inheritedProfile(forPath: projectPath)
    }

    /// Find which profile currently owns `directory` (exact normalized match), if any.
    func owner(ofDirectory directory: String) -> PCodeProfile? {
        let target = Self.normalizedPath(directory)
        return profiles.first { profile in
            profile.directories.contains { Self.normalizedPath($0) == target }
        }
    }

    static func normalizedPath(_ raw: String) -> String {
        let expanded = (raw as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL
        return url.path
    }

    static func abbreviatedPath(_ raw: String) -> String {
        let norm = normalizedPath(raw)
        let home = normalizedPath(NSHomeDirectory())
        if norm == home { return "~" }
        if norm.hasPrefix(home + "/") {
            return "~" + String(norm.dropFirst(home.count))
        }
        return norm
    }

    private static func pathComponents(_ path: String) -> [String] {
        URL(fileURLWithPath: path).standardizedFileURL.pathComponents.filter { $0 != "/" }
    }

    private static func components(_ child: [String], areWithin parent: [String]) -> Bool {
        guard child.count >= parent.count else { return false }
        for (c, p) in zip(child, parent) where c != p {
            return false
        }
        return true
    }
}

/// Auth status for one AI provider inside a profile.
struct PCodeProviderAuthStatus: Equatable, Sendable {
    let signedIn: Bool
    let detail: String
}

/// App-wide observable unified profile store, backed by `<config_dir>/profiles.json`.
@MainActor
final class PCodeProfileStore: ObservableObject {
    static let shared = PCodeProfileStore()

    /// Posted (main thread, `userInfo["profileID"]` = UUID) right before a profile is deleted.
    static let profileWillBeDeletedNotification = Notification.Name("PCodeProfileWillBeDeleted")

    static let orderedAuthProviders: [(id: String, label: String)] = [
        ("claude", "Claude"),
        ("openai-codex", "OpenAI Codex"),
        ("antigravity", "Antigravity"),
    ]

    static let credentialEnvKeys: [String] = [
        "CLAUDE_CONFIG_DIR",
        "PCODE_CODEX_CREDENTIALS_FILE",
        "CODEX_HOME",
        "PCODE_ANTIGRAVITY_APP_DATA_DIR",
    ]

    @Published private(set) var config: PCodeProfilesConfig
    @Published private(set) var authStatusByProfile: [UUID: [String: PCodeProviderAuthStatus]] = [:]
    @Published private(set) var loadingStatusProfiles: Set<UUID> = []
    @Published private(set) var activeSignIn: (profileID: UUID, provider: String)?
    @Published private(set) var signInMessage: String?
    @Published private(set) var signInError: String?
    @Published var pendingAntigravityCode = false

    var profiles: [PCodeProfile] { config.profiles }

    private let fileURL: URL?
    private let configDirURL: URL
    private let onDelete: @MainActor (UUID) -> Void
    private var signInProcess: Process?
    private var signInStdinPipe: Pipe?

    init(
        fileURL: URL? = PCodeProfileStore.defaultFileURL(),
        configDirURL: URL = PCodeProfileStore.defaultConfigDirURL(),
        onDelete: (@MainActor (UUID) -> Void)? = nil
    ) {
        self.fileURL = fileURL
        self.configDirURL = configDirURL
        self.onDelete = onDelete ?? { id in
            PCodeProfileStore.removeProfileCredentials(id, configDirURL: configDirURL)
        }
        self.config = fileURL.map(Self.load(from:)) ?? PCodeProfilesConfig()
    }

    nonisolated static func defaultConfigDirURL(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let raw = env["PCODE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        }
        if let xdg = env["XDG_CONFIG_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !xdg.isEmpty {
            return URL(fileURLWithPath: (xdg as NSString).expandingTildeInPath, isDirectory: true)
                .appendingPathComponent("pcode", isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".config/pcode", isDirectory: true)
    }

    nonisolated static func defaultFileURL() -> URL {
        defaultConfigDirURL().appendingPathComponent("profiles.json")
    }

    nonisolated static func load(from url: URL) -> PCodeProfilesConfig {
        guard let data = try? Data(contentsOf: url) else { return PCodeProfilesConfig() }
        return (try? JSONDecoder().decode(PCodeProfilesConfig.self, from: data)) ?? PCodeProfilesConfig()
    }

    func reload() {
        guard let fileURL else { return }
        let loaded = Self.load(from: fileURL)
        if loaded != config {
            config = loaded
        }
    }

    private func update(_ change: (inout PCodeProfilesConfig) -> Void) {
        var next = config
        change(&next)
        next.normalize()
        guard next != config else { return }
        config = next
        save(next)
    }

    private func save(_ value: PCodeProfilesConfig) {
        guard let fileURL else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    // MARK: - CRUD

    func profile(id: UUID) -> PCodeProfile? {
        config.profile(id: id)
    }

    func resolvedProfile(forProject projectPath: String?) -> PCodeResolvedProfile {
        config.resolve(forPath: projectPath)
    }

    func inheritedProfile(forProject projectPath: String?) -> PCodeResolvedProfile {
        config.inheritedProfile(forPath: projectPath)
    }

    func profile(forProject projectPath: String?) -> PCodeProfile {
        config.resolve(forPath: projectPath).profile
    }

    func overrideID(forProject projectPath: String?) -> UUID? {
        config.overrideID(forPath: projectPath)
    }

    @discardableResult
    func addProfile(name: String) -> PCodeProfile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = PCodeProfile(name: trimmed.isEmpty ? "Profile \(config.profiles.count + 1)" : trimmed)
        update { $0.profiles.append(profile) }
        return profile
    }

    func renameProfile(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update { cfg in
            guard let index = cfg.profiles.firstIndex(where: { $0.id == id }) else { return }
            cfg.profiles[index].name = trimmed
        }
    }

    func deleteProfile(_ id: UUID) {
        guard id != PCodeProfile.defaultID, config.profile(id: id) != nil else { return }
        NotificationCenter.default.post(
            name: Self.profileWillBeDeletedNotification, object: self, userInfo: ["profileID": id])
        update { cfg in
            cfg.profiles.removeAll { $0.id == id }
            cfg.projectOverrides = cfg.projectOverrides.filter { $0.value != id }
        }
        authStatusByProfile.removeValue(forKey: id)
        onDelete(id)
    }

    func setAllowAgent(_ allow: Bool, forProfile id: UUID) {
        update { cfg in
            guard let index = cfg.profiles.firstIndex(where: { $0.id == id }) else { return }
            cfg.profiles[index].allowAgent = allow
        }
    }

    /// Attach a folder to a profile (moving it off another profile if already claimed).
    func addDirectory(_ rawPath: String, to profileID: UUID) {
        guard profileID != PCodeProfile.defaultID else { return }
        let abbreviated = PCodeProfilesConfig.abbreviatedPath(rawPath)
        let normalized = PCodeProfilesConfig.normalizedPath(rawPath)
        guard !abbreviated.isEmpty else { return }
        update { cfg in
            for idx in cfg.profiles.indices {
                cfg.profiles[idx].directories.removeAll {
                    PCodeProfilesConfig.normalizedPath($0) == normalized
                }
            }
            guard let targetIdx = cfg.profiles.firstIndex(where: { $0.id == profileID }) else { return }
            cfg.profiles[targetIdx].directories.append(abbreviated)
        }
    }

    func removeDirectory(_ rawPath: String, from profileID: UUID) {
        let normalized = PCodeProfilesConfig.normalizedPath(rawPath)
        update { cfg in
            guard let index = cfg.profiles.firstIndex(where: { $0.id == profileID }) else { return }
            cfg.profiles[index].directories.removeAll {
                PCodeProfilesConfig.normalizedPath($0) == normalized
            }
        }
    }

    func owner(ofDirectory rawPath: String) -> PCodeProfile? {
        config.owner(ofDirectory: rawPath)
    }

    /// Set an explicit project override (`nil` = Inherit; passing `defaultID` = explicitly Default).
    func setProjectOverride(_ profileID: UUID?, forProject projectPath: String) {
        let normalized = PCodeProfilesConfig.normalizedPath(projectPath)
        guard !normalized.isEmpty else { return }
        update { cfg in
            // Drop any legacy non-normalized key for the same path.
            for key in Array(cfg.projectOverrides.keys) where PCodeProfilesConfig.normalizedPath(key) == normalized {
                cfg.projectOverrides.removeValue(forKey: key)
            }
            if let profileID, cfg.profile(id: profileID) != nil {
                cfg.projectOverrides[normalized] = profileID
            }
        }
    }

    // MARK: - Environment

    func profileDirectoryURL(for id: UUID) -> URL {
        configDirURL
            .appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    }

    /// Environment variables to inject when launching a host for `profile`.
    nonisolated static func environment(for profile: PCodeProfile, configDirURL: URL = defaultConfigDirURL()) -> [String: String] {
        var env: [String: String] = [
            "PCODE_PROFILE_ID": profile.id.uuidString,
            "PCODE_PROFILE_NAME": profile.name,
        ]
        if !profile.isDefault {
            let base = configDirURL
                .appendingPathComponent("profiles", isDirectory: true)
                .appendingPathComponent(profile.id.uuidString.lowercased(), isDirectory: true)
            env["CLAUDE_CONFIG_DIR"] = base.appendingPathComponent("claude").path
            env["PCODE_CODEX_CREDENTIALS_FILE"] = base.appendingPathComponent("codex-credentials.json").path
            env["CODEX_HOME"] = base.appendingPathComponent("codex").path
            env["PCODE_ANTIGRAVITY_APP_DATA_DIR"] = base.appendingPathComponent("antigravity").path
        }
        return env
    }

    /// Thread-safe resolution from disk for nonisolated spawn paths.
    nonisolated static func resolvedEnvironment(forProject projectPath: String?) -> [String: String] {
        let cfg = load(from: defaultFileURL())
        return environment(for: cfg.resolve(forPath: projectPath).profile)
    }

    func environment(for profile: PCodeProfile) -> [String: String] {
        Self.environment(for: profile, configDirURL: configDirURL)
    }

    func environment(forProject projectPath: String?) -> [String: String] {
        environment(for: profile(forProject: projectPath))
    }

    static func removeProfileCredentials(_ id: UUID, configDirURL: URL) {
        guard id != PCodeProfile.defaultID else { return }
        let dir = configDirURL
            .appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Provider auth status & sign-in / sign-out

    func refreshAuthStatus(for profileID: UUID) {
        guard !loadingStatusProfiles.contains(profileID) else { return }
        loadingStatusProfiles.insert(profileID)
        let idString = profileID.uuidString
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            PCodeWorkspaceMode.awaitLoginShellCache(timeout: 3)
            let launch = PCodeWorkspaceMode.launchConfig(
                ["--profile-auth", "status", "--profile", idString],
                directory: NSHomeDirectory()
            )
            let output = Self.runSubprocess(command: launch.command, env: launch.env)
            let parsed = Self.parseAuthStatusJSON(output.stdout)
            DispatchQueue.main.async {
                guard let self else { return }
                self.loadingStatusProfiles.remove(profileID)
                if let parsed {
                    self.authStatusByProfile[profileID] = parsed
                }
            }
        }
    }

    func signIn(provider: String, profileID: UUID) {
        cancelSignIn()
        activeSignIn = (profileID, provider)
        signInMessage = "Opening browser sign-in…"
        signInError = nil
        pendingAntigravityCode = false

        let idString = profileID.uuidString
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            PCodeWorkspaceMode.awaitLoginShellCache(timeout: 3)
            let launch = PCodeWorkspaceMode.launchConfig(
                ["--profile-auth", "login", provider, "--profile", idString],
                directory: NSHomeDirectory()
            )
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", launch.command]
            var env = ProcessInfo.processInfo.environment
            env.merge(launch.env) { _, new in new }
            process.environment = env

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            let stdinPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            process.standardInput = stdinPipe

            DispatchQueue.main.async {
                self?.signInProcess = process
                self?.signInStdinPipe = stdinPipe
            }

            stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
                for rawLine in chunk.components(separatedBy: .newlines) {
                    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !line.isEmpty else { continue }
                    DispatchQueue.main.async {
                        if line == "PCODE_NEEDS_CODE" {
                            self?.pendingAntigravityCode = true
                            self?.signInMessage = "Paste the authorization code from your browser."
                        } else {
                            self?.signInMessage = line
                        }
                    }
                }
            }

            var errData = Data()
            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty { errData.append(data) }
            }

            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                DispatchQueue.main.async {
                    self?.activeSignIn = nil
                    self?.signInProcess = nil
                    self?.signInStdinPipe = nil
                    self?.pendingAntigravityCode = false
                    self?.signInError = "Could not start sign-in."
                }
                return
            }

            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let status = process.terminationStatus

            DispatchQueue.main.async {
                guard let self else { return }
                let wasActive = self.activeSignIn?.profileID == profileID && self.activeSignIn?.provider == provider
                if wasActive {
                    self.activeSignIn = nil
                    self.signInProcess = nil
                    self.signInStdinPipe = nil
                    self.pendingAntigravityCode = false
                    if status != 0 {
                        self.signInError = errText.isEmpty ? "Sign-in did not complete." : errText
                    } else {
                        self.signInMessage = nil
                    }
                }
                self.refreshAuthStatus(for: profileID)
            }
        }
    }

    func submitAntigravityCode(_ code: String) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let pipe = signInStdinPipe else { return }
        if let data = (trimmed + "\n").data(using: .utf8) {
            try? pipe.fileHandleForWriting.write(contentsOf: data)
            try? pipe.fileHandleForWriting.close()
        }
        pendingAntigravityCode = false
        signInMessage = "Completing Antigravity sign-in…"
    }

    func cancelSignIn() {
        if let process = signInProcess, process.isRunning {
            process.terminate()
        }
        signInProcess = nil
        signInStdinPipe = nil
        activeSignIn = nil
        pendingAntigravityCode = false
        signInMessage = nil
    }

    func signOut(provider: String, profileID: UUID) {
        let idString = profileID.uuidString
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            PCodeWorkspaceMode.awaitLoginShellCache(timeout: 3)
            let launch = PCodeWorkspaceMode.launchConfig(
                ["--profile-auth", "logout", provider, "--profile", idString],
                directory: NSHomeDirectory()
            )
            _ = Self.runSubprocess(command: launch.command, env: launch.env)
            DispatchQueue.main.async {
                self?.refreshAuthStatus(for: profileID)
            }
        }
    }

    private static func runSubprocess(command: String, env: [String: String]) -> (stdout: String, stderr: String, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        var merged = ProcessInfo.processInfo.environment
        merged.merge(env) { _, new in new }
        process.environment = merged
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return ("", "", -1)
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? "",
            process.terminationStatus
        )
    }

    static func parseAuthStatusJSON(_ stdout: String) -> [String: PCodeProviderAuthStatus]? {
        for line in stdout.components(separatedBy: .newlines).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { continue }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let providers = json["providers"] as? [String: [String: Any]]
            else { continue }
            var result: [String: PCodeProviderAuthStatus] = [:]
            for (key, value) in providers {
                let signedIn = value["signed_in"] as? Bool ?? false
                let detail = value["detail"] as? String ?? (signedIn ? "Signed in" : "Not signed in")
                result[key] = PCodeProviderAuthStatus(signedIn: signedIn, detail: detail)
            }
            return result
        }
        return nil
    }
}
