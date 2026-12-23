import AppKit
import Combine
import Darwin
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
    var fallbackModels: [String] = []

    var isDefault: Bool { id == Self.defaultID }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case directories
        case allowAgent = "allow_agent"
        case fallbackModels = "fallback_models"
    }

    init(
        id: UUID = UUID(),
        name: String,
        directories: [String] = [],
        allowAgent: Bool = true,
        fallbackModels: [String] = []
    ) {
        self.id = id
        self.name = name
        self.directories = directories
        self.allowAgent = allowAgent
        self.fallbackModels = fallbackModels
    }

    private struct LossyString: Decodable {
        let value: String?
        init(from decoder: Decoder) throws { value = try? String(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        let rawName = (try container.decodeIfPresent(String.self, forKey: .name) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        name = rawName.isEmpty ? "Profile" : rawName
        directories = (try container.decodeIfPresent([LossyString].self, forKey: .directories) ?? [])
            .compactMap(\.value)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        allowAgent = try container.decodeIfPresent(Bool.self, forKey: .allowAgent) ?? true
        fallbackModels = (try container.decodeIfPresent([LossyString].self, forKey: .fallbackModels) ?? [])
            .compactMap(\.value)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(directories, forKey: .directories)
        try container.encode(allowAgent, forKey: .allowAgent)
        if !fallbackModels.isEmpty {
            try container.encode(fallbackModels, forKey: .fallbackModels)
        }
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
        for var profile in profiles where seen.insert(profile.id).inserted {
            var seenDirs: Set<String> = []
            profile.directories = profile.directories.filter { dir in
                seenDirs.insert(Self.normalizedPath(dir)).inserted
            }
            var seenFallbacks: Set<String> = []
            profile.fallbackModels = profile.fallbackModels.compactMap { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seenFallbacks.insert(trimmed).inserted else { return nil }
                return trimmed
            }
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

    /// Memoized (see `PCodePathMemo`): resolving symlinks stats the disk, and the
    /// sidebar resolves a profile for every folder row on each recompute.
    static func normalizedPath(_ raw: String) -> String {
        PCodePathMemos.profilePaths(raw)
    }

    static func uncachedNormalizedPath(_ raw: String) -> String {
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
        PCodePathMemos.profileComponents(path)
    }

    static func uncachedPathComponents(_ path: String) -> [String] {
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
    let canSignOut: Bool
}

/// One MCP server as seen from a profile (`pcode --profile-auth mcp-status`).
struct PCodeMCPServer: Decodable, Equatable, Identifiable, Sendable {
    let name: String
    let transport: String
    let url: String?
    let oauth: Bool
    /// `nil` for servers without OAuth.
    let signedIn: Bool?
    var defaultOn: Bool
    /// "global" (mcp.json's own `enabled`) or "profile" (this profile overrides it).
    var defaultSource: String
    let description: String?

    var id: String { name }
    var defaultIsProfileOverride: Bool { defaultSource == "profile" }
}

/// MCP servers and their per-profile state for one profile.
struct PCodeMCPStatus: Decodable, Equatable, Sendable {
    let configPath: String
    /// Problem reading mcp.json, if any (the server list may then be empty).
    let error: String?
    var servers: [PCodeMCPServer]
}

/// One profile environment variable; values never leave the CLI.
struct PCodeProfileEnvVar: Decodable, Equatable, Identifiable, Sendable {
    let name: String
    /// Whether shell commands run by the agent may see it.
    var shell: Bool

    var id: String { name }
}

/// One named `/chain` returned by `pcode --profile-auth fallback-catalog`.
struct PCodeFallbackChainInfo: Decodable, Equatable, Identifiable, Sendable {
    let name: String
    let members: [String]

    var id: String { name }
    var spec: String { "chain:\(name)" }
}

/// One model team (a lead model plus a worker model) from `fallback-catalog`,
/// `session_state`, `session.json`, or `<config_dir>/teams.json`.
struct PCodeModelTeamInfo: Codable, Hashable, Equatable, Identifiable, Sendable {
    let name: String
    let lead: String
    let worker: String

    var id: String { name }
    var spec: String { "team:\(name)" }

    /// Short display form of a model spec: strips the `provider:` prefix unless
    /// it starts with `chain:` (matching `src/pcode/app.py`'s toolbar).
    static func shortModelName(_ spec: String) -> String {
        if !spec.hasPrefix("chain:"), let colon = spec.firstIndex(of: ":") {
            return String(spec[spec.index(after: colon)...])
        }
        return spec
    }

    /// Short display form of `worker` matching `src/pcode/app.py`'s toolbar.
    var shortWorker: String {
        Self.shortModelName(worker)
    }

    init(name: String, lead: String, worker: String) {
        self.name = name
        self.lead = lead
        self.worker = worker
    }

    enum CodingKeys: String, CodingKey {
        case name, lead, worker
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(String.self, forKey: .name)
        let lead = try container.decode(String.self, forKey: .lead)
        let worker = try container.decode(String.self, forKey: .worker)
        guard !name.isEmpty, !lead.isEmpty, !worker.isEmpty else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Model team name, lead, and worker must be non-empty."
                )
            )
        }
        self.name = name
        self.lead = lead
        self.worker = worker
    }

    /// Parse one team dictionary (`{"name", "lead", "worker"}`) from a
    /// `JSONSerialization` payload (`session_state`, `session_metadata`, `ready`).
    static func decode(_ raw: Any?) -> PCodeModelTeamInfo? {
        guard let dict = raw as? [String: Any],
              let name = dict["name"] as? String, !name.isEmpty,
              let lead = dict["lead"] as? String, !lead.isEmpty,
              let worker = dict["worker"] as? String, !worker.isEmpty
        else { return nil }
        return PCodeModelTeamInfo(name: name, lead: lead, worker: worker)
    }

    /// Parse a list of team dictionaries from a `JSONSerialization` payload,
    /// skipping malformed entries.
    static func decodeList(_ raw: Any?) -> [PCodeModelTeamInfo] {
        guard let items = raw as? [Any] else { return [] }
        return items.compactMap(decode)
    }

    /// Load configured teams from `<config_dir>/teams.json` if the file exists and
    /// holds a `"teams"` object (`nil` when absent or unreadable; empty array when
    /// present with no valid teams). Sorted by name; malformed entries are skipped.
    static func loadTeamsFromDiskIfPresent(
        configDir: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [PCodeModelTeamInfo]? {
        let dir = configDir ?? PCodeProfileStore.defaultConfigDirURL(env: environment)
        let url = dir.appendingPathComponent("teams.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawTeams = root["teams"] as? [String: Any]
        else { return nil }
        var teams: [PCodeModelTeamInfo] = []
        for (name, value) in rawTeams {
            guard PCodeProfileStore.isValidTeamName(name),
                  let entry = value as? [String: Any],
                  let rawLead = entry["lead"] as? String,
                  let rawWorker = entry["worker"] as? String
            else { continue }
            let lead = rawLead.trimmingCharacters(in: .whitespacesAndNewlines)
            let worker = rawWorker.trimmingCharacters(in: .whitespacesAndNewlines)
            guard PCodeProfileStore.isValidFallbackSpec(lead),
                  PCodeProfileStore.isValidFallbackSpec(worker)
            else { continue }
            teams.append(PCodeModelTeamInfo(name: name, lead: lead, worker: worker))
        }
        return teams.sorted { $0.name < $1.name }
    }

    /// Load configured teams from `<config_dir>/teams.json`, sorted by name,
    /// skipping malformed entries.
    static func loadTeamsFromDisk(
        configDir: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [PCodeModelTeamInfo] {
        loadTeamsFromDiskIfPresent(configDir: configDir, environment: environment) ?? []
    }
}

/// Models and `/chain`s available as rate-limit backups for a profile, plus
/// its model teams.
struct PCodeFallbackCatalog: Decodable, Equatable, Sendable {
    let chains: [PCodeFallbackChainInfo]
    let models: [String]
    let providers: [String: String]
    /// Absent from older `pcode` versions.
    let teams: [PCodeModelTeamInfo]

    init(
        chains: [PCodeFallbackChainInfo],
        models: [String],
        providers: [String: String],
        teams: [PCodeModelTeamInfo] = []
    ) {
        self.chains = chains
        self.models = models
        self.providers = providers
        self.teams = teams
    }

    private enum CodingKeys: String, CodingKey {
        case chains, models, providers, teams
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        chains = try container.decode([PCodeFallbackChainInfo].self, forKey: .chains)
        models = try container.decode([String].self, forKey: .models)
        providers = try container.decode([String: String].self, forKey: .providers)
        teams = try container.decodeIfPresent([PCodeModelTeamInfo].self, forKey: .teams) ?? []
    }
}

/// Output of one `pcode` CLI run.
struct PCodeCLIOutput: Equatable, Sendable {
    let stdout: String
    let stderr: String
    let status: Int32

    /// Last non-empty stderr line, the CLI's error message on failure. Earlier lines can be
    /// direnv's, which colors its output even when stderr is a pipe.
    var errorMessage: String? {
        stderr.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
    }
}

/// Runs `pcode <args>` with optional stdin bytes, blocking; called off the main thread.
typealias PCodeCLIRunner = @Sendable (_ args: [String], _ stdin: Data?) -> PCodeCLIOutput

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

    nonisolated static let credentialEnvKeys: [String] = [
        "CLAUDE_CONFIG_DIR",
        "PCODE_CODEX_CREDENTIALS_FILE",
        "CODEX_HOME",
        "PCODE_ANTIGRAVITY_APP_DATA_DIR",
        "PCODE_MCP_CREDENTIALS_FILE",
    ]

    @Published private(set) var config: PCodeProfilesConfig {
        didSet { resolvedCache.removeAll() }
    }
    /// `config.resolve(forPath:)` per raw path, valid for the current `config` and path-memo
    /// generation: the sidebar resolves every folder row on each recompute.
    private var resolvedCache: [String: PCodeResolvedProfile] = [:]
    private var resolvedCacheGeneration = -1
    @Published private(set) var authStatusByProfile: [UUID: [String: PCodeProviderAuthStatus]] = [:]
    @Published private(set) var loadingStatusProfiles: Set<UUID> = []
    @Published private(set) var activeSignIn: (profileID: UUID, provider: String)?
    @Published private(set) var signInMessage: String?
    @Published private(set) var signInError: String?
    @Published private(set) var signInErrorProfileID: UUID?
    @Published var pendingAntigravityCode = false

    @Published private(set) var mcpStatusByProfile: [UUID: PCodeMCPStatus] = [:]
    @Published private(set) var loadingMCPProfiles: Set<UUID> = []
    /// Last failed MCP command per profile (stderr of the CLI).
    @Published private(set) var mcpErrorByProfile: [UUID: String] = [:]
    @Published private(set) var activeMCPSignIn: (profileID: UUID, server: String)?
    @Published private(set) var mcpSignInMessage: String?

    @Published private(set) var envVarsByProfile: [UUID: [PCodeProfileEnvVar]] = [:]
    @Published private(set) var loadingEnvProfiles: Set<UUID> = []
    /// Last failed env command per profile (stderr of the CLI).
    @Published private(set) var envErrorByProfile: [UUID: String] = [:]

    @Published private(set) var fallbackCatalogByProfile: [UUID: PCodeFallbackCatalog] = [:]
    @Published private(set) var loadingFallbackCatalogProfiles: Set<UUID> = []
    @Published private(set) var fallbackCatalogErrorByProfile: [UUID: String] = [:]
    /// Last failed `team-save`/`team-remove` per profile (stderr of the CLI).
    @Published private(set) var teamErrorByProfile: [UUID: String] = [:]

    var profiles: [PCodeProfile] { config.profiles }

    private let fileURL: URL?
    private let configDirURL: URL
    private let onDelete: @MainActor (UUID) -> Void
    private var signInGeneration = 0
    private var signInProcess: Process?
    private var signInStdinPipe: Pipe?
    private let cliRunner: PCodeCLIRunner
    private var mcpRefreshGeneration: [UUID: Int] = [:]
    private var envRefreshGeneration: [UUID: Int] = [:]
    private var fallbackCatalogRefreshGeneration: [UUID: Int] = [:]
    private var mcpSignInGeneration = 0
    private var mcpSignInProcess: Process?

    init(
        fileURL: URL? = PCodeProfileStore.defaultFileURL(),
        configDirURL: URL = PCodeProfileStore.defaultConfigDirURL(),
        cliRunner: @escaping PCodeCLIRunner = { PCodeProfileStore.runPcodeCLI($0, stdin: $1) },
        onDelete: (@MainActor (UUID) -> Void)? = nil
    ) {
        self.fileURL = fileURL
        self.configDirURL = configDirURL
        self.cliRunner = cliRunner
        self.onDelete = onDelete ?? { id in
            PCodeProfileStore.removeProfileCredentials(id, configDirURL: configDirURL)
            PCodeBrowserSettingsStore.removeProfileData(id)
            PCodeConductor.removeProfileData(id)
        }
        self.config = fileURL.flatMap(Self.loadIfReadable(from:)) ?? PCodeProfilesConfig()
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

    nonisolated static func loadIfReadable(from url: URL) -> PCodeProfilesConfig? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PCodeProfilesConfig.self, from: data)
    }

    nonisolated static func load(from url: URL) -> PCodeProfilesConfig {
        loadIfReadable(from: url) ?? PCodeProfilesConfig()
    }

    func reload() {
        // Coarse invalidation point for memoized path normalization (symlinks may have moved).
        PCodePathMemos.invalidateAll()
        guard let fileURL else { return }
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            let empty = PCodeProfilesConfig()
            if config != empty { config = empty }
            return
        }
        guard let loaded = Self.loadIfReadable(from: fileURL) else { return }
        if loaded != config {
            config = loaded
        }
    }

    private func withFileLock(for url: URL, _ body: () -> Void) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lockPath = url.path + ".lock"
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        if fd >= 0 {
            _ = flock(fd, LOCK_EX)
            defer {
                _ = flock(fd, LOCK_UN)
                close(fd)
            }
            body()
        } else {
            body()
        }
    }

    private func update(_ change: (inout PCodeProfilesConfig) -> Void) {
        guard let fileURL else {
            var next = config
            change(&next)
            next.normalize()
            guard next != config else { return }
            config = next
            return
        }
        withFileLock(for: fileURL) {
            let disk = Self.loadIfReadable(from: fileURL)
            var next = disk ?? config
            change(&next)
            next.normalize()
            if next != disk {
                save(next)
            }
            if next != config {
                config = next
            }
        }
    }

    private func save(_ value: PCodeProfilesConfig) {
        guard let fileURL else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    // MARK: - CRUD

    func profile(id: UUID) -> PCodeProfile? {
        config.profile(id: id)
    }

    func resolvedProfile(forProject projectPath: String?) -> PCodeResolvedProfile {
        guard let projectPath else { return config.resolve(forPath: nil) }
        let generation = PCodePathMemos.profilePaths.generation
        if generation != resolvedCacheGeneration || resolvedCache.count >= 1024 {
            resolvedCache.removeAll()
            resolvedCacheGeneration = generation
        }
        if let cached = resolvedCache[projectPath] { return cached }
        let resolved = config.resolve(forPath: projectPath)
        resolvedCache[projectPath] = resolved
        return resolved
    }

    func inheritedProfile(forProject projectPath: String?) -> PCodeResolvedProfile {
        config.inheritedProfile(forPath: projectPath)
    }

    func profile(forProject projectPath: String?) -> PCodeProfile {
        resolvedProfile(forProject: projectPath).profile
    }

    /// The sidebar's tag for a project: its profile's name, or nil for the Default profile.
    func tag(forProject projectPath: String?) -> String? {
        let profile = profile(forProject: projectPath)
        return profile.isDefault ? nil : profile.name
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
        if activeSignIn?.profileID == id {
            cancelSignIn()
        }
        if signInErrorProfileID == id {
            clearSignInError()
        }
        if activeMCPSignIn?.profileID == id {
            cancelMCPSignIn()
        }
        NotificationCenter.default.post(
            name: Self.profileWillBeDeletedNotification, object: self, userInfo: ["profileID": id])
        update { cfg in
            cfg.profiles.removeAll { $0.id == id }
            cfg.projectOverrides = cfg.projectOverrides.filter { $0.value != id }
        }
        authStatusByProfile.removeValue(forKey: id)
        mcpStatusByProfile.removeValue(forKey: id)
        mcpErrorByProfile.removeValue(forKey: id)
        envVarsByProfile.removeValue(forKey: id)
        envErrorByProfile.removeValue(forKey: id)
        fallbackCatalogByProfile.removeValue(forKey: id)
        fallbackCatalogErrorByProfile.removeValue(forKey: id)
        onDelete(id)
    }

    /// Reusing a signed-in website store requires a durable opt-out. `save`
    /// is best effort, so an in-memory change alone is not sufficient.
    func isHumanOnly(_ id: UUID) -> Bool {
        guard config.profile(id: id)?.allowAgent == false else { return false }
        guard let fileURL else { return true }
        return Self.loadIfReadable(from: fileURL)?.profile(id: id)?.allowAgent == false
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
        PCodePathMemos.invalidateAll()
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

    func addFallbackModel(_ rawSpec: String, to profileID: UUID) {
        let trimmed = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        let known = fallbackCatalogByProfile[profileID].map {
            Self.knownProviderNames.union($0.providers.keys)
        }
        guard Self.isValidFallbackSpec(trimmed, knownProviders: known) else { return }
        update { cfg in
            guard let index = cfg.profiles.firstIndex(where: { $0.id == profileID }) else { return }
            if !cfg.profiles[index].fallbackModels.contains(trimmed) {
                cfg.profiles[index].fallbackModels.append(trimmed)
            }
        }
    }

    func removeFallbackModel(_ rawSpec: String, from profileID: UUID) {
        let trimmed = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        update { cfg in
            guard let index = cfg.profiles.firstIndex(where: { $0.id == profileID }) else { return }
            cfg.profiles[index].fallbackModels.removeAll { $0 == trimmed }
        }
    }

    func moveFallbackModel(at index: Int, by delta: Int, in profileID: UUID) {
        update { cfg in
            guard let profileIdx = cfg.profiles.firstIndex(where: { $0.id == profileID }) else { return }
            let count = cfg.profiles[profileIdx].fallbackModels.count
            let target = index + delta
            guard index >= 0, index < count, target >= 0, target < count, target != index else { return }
            let item = cfg.profiles[profileIdx].fallbackModels.remove(at: index)
            cfg.profiles[profileIdx].fallbackModels.insert(item, at: target)
        }
    }

    func owner(ofDirectory rawPath: String) -> PCodeProfile? {
        config.owner(ofDirectory: rawPath)
    }

    /// Set an explicit project override (`nil` = Inherit; passing `defaultID` = explicitly Default).
    func setProjectOverride(_ profileID: UUID?, forProject projectPath: String) {
        PCodePathMemos.invalidateAll()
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
            env["PCODE_MCP_CREDENTIALS_FILE"] = base.appendingPathComponent("mcp-credentials.json").path
        }
        return env
    }

    /// Thread-safe resolution from disk for nonisolated spawn paths.
    nonisolated static func resolvedEnvironment(forProject projectPath: String?) -> [String: String] {
        let cfg = load(from: defaultFileURL())
        return environment(for: cfg.resolve(forPath: projectPath).profile)
    }

    /// Thread-safe resolution from disk for an explicit profile ID (used by global Conductor).
    nonisolated static func resolvedEnvironment(forProfileID profileID: UUID?) -> [String: String] {
        let cfg = load(from: defaultFileURL())
        let profile = profileID.flatMap { id in cfg.profiles.first { $0.id == id } }
            ?? cfg.defaultProfile
        return environment(for: profile)
    }

    /// Reads the profile's shell-visible `BROWSER` variable from `env.json`, if set.
    nonisolated static func shellVisibleBrowser(
        forProfileID id: UUID,
        configDirURL: URL = defaultConfigDirURL()
    ) -> String? {
        let envURL = configDirURL
            .appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent("env.json")
        let fd = open(envURL.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_size < 1 << 20,
              let data = try? handle.readToEnd(),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vars = root["vars"] as? [String: Any],
              let entry = vars["BROWSER"] as? [String: Any],
              (entry["shell"] as? Bool) == true,
              let value = (entry["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else { return nil }
        return value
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

    func clearSignInError() {
        signInError = nil
        signInErrorProfileID = nil
    }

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
            let output = Self.runSubprocess(command: launch.command, env: launch.env, timeout: 20)
            let parsed = Self.parseAuthStatusJSON(output.stdout)
            DispatchQueue.main.async {
                guard let self else { return }
                self.loadingStatusProfiles.remove(profileID)
                if let parsed, self.profile(id: profileID) != nil {
                    self.authStatusByProfile[profileID] = parsed
                }
            }
        }
    }

    func signIn(provider: String, profileID: UUID) {
        cancelSignIn()
        signInGeneration += 1
        let generation = signInGeneration
        activeSignIn = (profileID, provider)
        signInMessage = "Opening browser sign-in…"
        clearSignInError()
        pendingAntigravityCode = false

        Self.runStreamingCLI(
            ["--profile-auth", "login", provider, "--profile", profileID.uuidString],
            register: { [weak self] process, stdinPipe in
                guard let self, self.signInGeneration == generation else { return false }
                self.signInProcess = process
                self.signInStdinPipe = stdinPipe
                return true
            },
            onLines: { [weak self] lines in
                guard let self, self.signInGeneration == generation else { return }
                for line in lines {
                    if line == "PCODE_NEEDS_CODE" {
                        self.pendingAntigravityCode = true
                        self.signInMessage = "Paste the authorization code from your browser."
                    } else {
                        self.signInMessage = line
                    }
                }
            },
            onExit: { [weak self] status, errText in
                guard let self else { return }
                if self.signInGeneration == generation {
                    self.activeSignIn = nil
                    self.signInProcess = nil
                    self.signInStdinPipe = nil
                    self.pendingAntigravityCode = false
                    if status == Self.launchFailedStatus {
                        self.signInError = "Could not start sign-in."
                        self.signInErrorProfileID = profileID
                        return
                    }
                    if status != 0 {
                        self.signInError = errText.isEmpty ? "Sign-in did not complete." : errText
                        self.signInErrorProfileID = profileID
                    } else {
                        self.signInMessage = nil
                    }
                }
                if self.profile(id: profileID) != nil {
                    self.refreshAuthStatus(for: profileID)
                }
            }
        )
    }

    /// Exit status `runStreamingCLI` reports when the process could not be started.
    nonisolated static let launchFailedStatus: Int32 = -1

    /// Run `pcode <args>` off the main thread, streaming its stdout lines.
    ///
    /// All callbacks run on the main thread. `register` runs just before launch
    /// with the process and its stdin pipe; returning false skips the run (a
    /// newer attempt superseded it). `onExit` gets the exit status (or
    /// `launchFailedStatus`) and the trimmed stderr.
    nonisolated private static func runStreamingCLI(
        _ args: [String],
        register: @escaping @MainActor (Process, Pipe) -> Bool,
        onLines: @escaping @MainActor ([String]) -> Void,
        onExit: @escaping @MainActor (Int32, String) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            PCodeWorkspaceMode.awaitLoginShellCache(timeout: 3)
            let launch = PCodeWorkspaceMode.launchConfig(args, directory: NSHomeDirectory())
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "exec \(launch.command)"]
            process.environment = Self.subprocessEnvironment(launch.env)

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            let stdinPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            process.standardInput = stdinPipe

            let shouldLaunch: Bool = DispatchQueue.main.sync {
                MainActor.assumeIsolated { register(process, stdinPipe) }
            }
            guard shouldLaunch else { return }

            let ioLock = NSLock()
            var stdoutBuffer = Data()
            var errData = Data()

            stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                var completedLines: [String] = []
                ioLock.lock()
                stdoutBuffer.append(data)
                while let newlineIndex = stdoutBuffer.firstIndex(of: 0x0A) {
                    let lineData = stdoutBuffer[stdoutBuffer.startIndex..<newlineIndex]
                    stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...newlineIndex)
                    if let line = String(data: lineData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       !line.isEmpty
                    {
                        completedLines.append(line)
                    }
                }
                ioLock.unlock()

                if !completedLines.isEmpty {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { onLines(completedLines) }
                    }
                }
            }

            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                ioLock.lock()
                errData.append(data)
                ioLock.unlock()
            }

            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { onExit(Self.launchFailedStatus, "") }
                }
                return
            }

            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            let trailingErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            ioLock.lock()
            errData.append(trailingErr)
            let errText = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            ioLock.unlock()
            let status = process.terminationStatus

            DispatchQueue.main.async {
                MainActor.assumeIsolated { onExit(status, errText) }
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
        signInGeneration += 1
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
        if signInErrorProfileID == profileID {
            clearSignInError()
        }
        let idString = profileID.uuidString
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            PCodeWorkspaceMode.awaitLoginShellCache(timeout: 3)
            let launch = PCodeWorkspaceMode.launchConfig(
                ["--profile-auth", "logout", provider, "--profile", idString],
                directory: NSHomeDirectory()
            )
            _ = Self.runSubprocess(command: launch.command, env: launch.env, timeout: 20)
            DispatchQueue.main.async {
                guard let self, self.profile(id: profileID) != nil else { return }
                self.refreshAuthStatus(for: profileID)
            }
        }
    }

    // MARK: - MCP servers

    func clearMCPError(for profileID: UUID) {
        mcpErrorByProfile.removeValue(forKey: profileID)
    }

    /// Reload `mcp-status` for `profileID`. Only the newest refresh's result is kept.
    @discardableResult
    func refreshMCPStatus(for profileID: UUID) -> Task<Void, Never> {
        let generation = (mcpRefreshGeneration[profileID] ?? 0) + 1
        mcpRefreshGeneration[profileID] = generation
        loadingMCPProfiles.insert(profileID)
        return Task { @MainActor [weak self] in
            guard let self else { return }
            let output = await self.runProfileCLI(["mcp-status"], profileID: profileID)
            guard self.mcpRefreshGeneration[profileID] == generation else { return }
            self.loadingMCPProfiles.remove(profileID)
            guard self.profile(id: profileID) != nil else { return }
            if output.status == 0, let parsed = Self.parseMCPStatusJSON(output.stdout) {
                self.mcpStatusByProfile[profileID] = parsed
            } else {
                self.mcpErrorByProfile[profileID] = output.errorMessage ?? "Could not read MCP servers."
            }
        }
    }

    /// Set whether `server` starts enabled in this profile's sessions; `nil` = inherit mcp.json.
    @discardableResult
    func setMCPDefault(_ on: Bool?, server: String, profileID: UUID) -> Task<String?, Never> {
        // Optimistic, so the toggle doesn't bounce back while the CLI runs.
        if let on, var status = mcpStatusByProfile[profileID],
           let index = status.servers.firstIndex(where: { $0.name == server })
        {
            status.servers[index].defaultOn = on
            if !(profile(id: profileID)?.isDefault ?? true) {
                status.servers[index].defaultSource = "profile"
            }
            mcpStatusByProfile[profileID] = status
        }
        // A refresh already in flight read the file before this change; drop it
        // so it can't flip the toggle back. The command's own refresh follows.
        mcpRefreshGeneration[profileID, default: 0] += 1
        let value = on.map { $0 ? "on" : "off" } ?? "inherit"
        return runMCPCommand(["mcp-default", server, value], profileID: profileID)
    }

    @discardableResult
    func mcpSignOut(server: String, profileID: UUID) -> Task<String?, Never> {
        runMCPCommand(["mcp-logout", server], profileID: profileID)
    }

    /// Add a remote server to the shared mcp.json. Returns the CLI error, if any.
    func addMCPServer(
        name: String,
        url: String,
        oauth: Bool,
        clientID: String?,
        clientSecretVar: String?,
        description: String?,
        profileID: UUID
    ) async -> String? {
        var args = ["mcp-add", name, url]
        if oauth { args.append("--oauth") }
        // Joined `--flag=value`: free text such as `--profile` or `--oauth` must
        // stay a value, never be read as a flag of its own.
        if let clientID = Self.nonEmpty(clientID) { args.append("--client-id=\(clientID)") }
        if let secretVar = Self.nonEmpty(clientSecretVar) { args.append("--client-secret-var=\(secretVar)") }
        if let description = Self.nonEmpty(description) { args.append("--description=\(description)") }
        return await runMCPCommand(args, profileID: profileID).value
    }

    @discardableResult
    func removeMCPServer(_ server: String, profileID: UUID) -> Task<String?, Never> {
        runMCPCommand(["mcp-remove", server], profileID: profileID)
    }

    /// Run one MCP mutation, record its error, then refresh the list.
    @discardableResult
    private func runMCPCommand(_ action: [String], profileID: UUID) -> Task<String?, Never> {
        clearMCPError(for: profileID)
        return Task { @MainActor [weak self] in
            guard let self else { return nil }
            let output = await self.runProfileCLI(action, profileID: profileID, serial: true)
            let error = output.status == 0 ? nil : (output.errorMessage ?? "\(action[0]) failed.")
            guard self.profile(id: profileID) != nil else { return error }
            if let error { self.mcpErrorByProfile[profileID] = error }
            if self.profile(id: profileID) != nil {
                await self.refreshMCPStatus(for: profileID).value
                // A refresh success must not hide the command's own failure.
                if let error { self.mcpErrorByProfile[profileID] = error }
            }
            return error
        }
    }

    /// Start the browser OAuth sign-in for `server`; cancel with `cancelMCPSignIn`.
    func mcpSignIn(server: String, profileID: UUID) {
        cancelMCPSignIn()
        mcpSignInGeneration += 1
        let generation = mcpSignInGeneration
        activeMCPSignIn = (profileID, server)
        mcpSignInMessage = "Opening browser sign-in…"
        clearMCPError(for: profileID)

        Self.runStreamingCLI(
            ["--profile-auth", "mcp-login", server, "--profile", profileID.uuidString],
            register: { [weak self] process, stdinPipe in
                guard let self, self.mcpSignInGeneration == generation else { return false }
                self.mcpSignInProcess = process
                try? stdinPipe.fileHandleForWriting.close()
                return true
            },
            onLines: { [weak self] lines in
                guard let self, self.mcpSignInGeneration == generation, let last = lines.last else { return }
                self.mcpSignInMessage = last
            },
            onExit: { [weak self] status, errText in
                guard let self else { return }
                if self.mcpSignInGeneration == generation {
                    self.activeMCPSignIn = nil
                    self.mcpSignInProcess = nil
                    self.mcpSignInMessage = nil
                    if status == Self.launchFailedStatus {
                        self.mcpErrorByProfile[profileID] = "Could not start sign-in."
                    } else if status != 0 {
                        let message = PCodeCLIOutput(stdout: "", stderr: errText, status: status).errorMessage
                        self.mcpErrorByProfile[profileID] = message ?? "Sign-in did not complete."
                    }
                }
                if self.profile(id: profileID) != nil {
                    self.refreshMCPStatus(for: profileID)
                }
            }
        )
    }

    func cancelMCPSignIn() {
        mcpSignInGeneration += 1
        if let process = mcpSignInProcess, process.isRunning {
            process.terminate()
        }
        mcpSignInProcess = nil
        activeMCPSignIn = nil
        mcpSignInMessage = nil
    }

    // MARK: - Profile environment variables

    func clearEnvError(for profileID: UUID) {
        envErrorByProfile.removeValue(forKey: profileID)
    }

    /// Reload `env-list` (names only) for `profileID`. Only the newest refresh's result is kept.
    @discardableResult
    func refreshEnvVars(for profileID: UUID) -> Task<Void, Never> {
        let generation = (envRefreshGeneration[profileID] ?? 0) + 1
        envRefreshGeneration[profileID] = generation
        loadingEnvProfiles.insert(profileID)
        return Task { @MainActor [weak self] in
            guard let self else { return }
            let output = await self.runProfileCLI(["env-list"], profileID: profileID)
            guard self.envRefreshGeneration[profileID] == generation else { return }
            self.loadingEnvProfiles.remove(profileID)
            guard self.profile(id: profileID) != nil else { return }
            if output.status == 0, let vars = Self.parseEnvListJSON(output.stdout) {
                self.envVarsByProfile[profileID] = vars
            } else {
                self.envErrorByProfile[profileID] = output.errorMessage ?? "Could not read environment variables."
            }
        }
    }

    /// Store `value` for `name`. The value reaches the CLI only through its stdin.
    /// Returns the CLI error, if any.
    func setEnvVar(name: String, value: String, shell: Bool, profileID: UUID) async -> String? {
        // Always explicit: replacing an existing variable must not keep its old
        // visibility when the sheet says otherwise.
        let args = ["env-set", name, shell ? "--shell" : "--no-shell"]
        return await runEnvCommand(args, stdin: Data(value.utf8), profileID: profileID).value
    }

    @discardableResult
    func unsetEnvVar(_ name: String, profileID: UUID) -> Task<String?, Never> {
        runEnvCommand(["env-unset", name], profileID: profileID)
    }

    @discardableResult
    func setEnvVarShellVisible(_ visible: Bool, name: String, profileID: UUID) -> Task<String?, Never> {
        if var vars = envVarsByProfile[profileID], let index = vars.firstIndex(where: { $0.name == name }) {
            vars[index].shell = visible
            envVarsByProfile[profileID] = vars
        }
        envRefreshGeneration[profileID, default: 0] += 1  // As in `setMCPDefault`.
        return runEnvCommand(["env-shell", name, visible ? "on" : "off"], profileID: profileID)
    }

    private func runEnvCommand(_ action: [String], stdin: Data? = nil, profileID: UUID) -> Task<String?, Never> {
        clearEnvError(for: profileID)
        return Task { @MainActor [weak self] in
            guard let self else { return nil }
            let output = await self.runProfileCLI(action, profileID: profileID, stdin: stdin, serial: true)
            let error = output.status == 0 ? nil : (output.errorMessage ?? "\(action[0]) failed.")
            guard self.profile(id: profileID) != nil else { return error }
            if let error { self.envErrorByProfile[profileID] = error }
            if self.profile(id: profileID) != nil {
                await self.refreshEnvVars(for: profileID).value
                if let error { self.envErrorByProfile[profileID] = error }
            }
            return error
        }
    }

    // MARK: - Rate-limit backup catalog

    /// Reload available models and `/chain`s for `profileID`.
    @discardableResult
    func refreshFallbackCatalog(for profileID: UUID) -> Task<Void, Never> {
        let generation = (fallbackCatalogRefreshGeneration[profileID] ?? 0) + 1
        fallbackCatalogRefreshGeneration[profileID] = generation
        loadingFallbackCatalogProfiles.insert(profileID)
        fallbackCatalogErrorByProfile.removeValue(forKey: profileID)
        return Task { @MainActor [weak self] in
            guard let self else { return }
            let output = await self.runProfileCLI(["fallback-catalog"], profileID: profileID)
            guard self.fallbackCatalogRefreshGeneration[profileID] == generation else { return }
            self.loadingFallbackCatalogProfiles.remove(profileID)
            guard self.profile(id: profileID) != nil else { return }
            if output.status == 0, let catalog = Self.parseFallbackCatalogJSON(output.stdout) {
                self.fallbackCatalogByProfile[profileID] = catalog
                // Teams live globally in `<config_dir>/teams.json`, so keep other
                // cached profiles' team lists in sync when any profile refreshes.
                for (otherID, existing) in self.fallbackCatalogByProfile
                    where otherID != profileID && existing.teams != catalog.teams {
                    self.fallbackCatalogByProfile[otherID] = PCodeFallbackCatalog(
                        chains: existing.chains,
                        models: existing.models,
                        providers: existing.providers,
                        teams: catalog.teams
                    )
                }
            } else {
                self.fallbackCatalogErrorByProfile[profileID] =
                    output.errorMessage ?? "Could not load available models."
            }
        }
    }

    // MARK: - Model teams

    /// Create or replace team `name` via `team-save`, then reload the catalog.
    /// Returns the CLI's error message on failure. Pass `recordError: false`
    /// when a sheet renders the returned error inline.
    @discardableResult
    func saveTeam(
        name: String, lead: String, worker: String, profileID: UUID, recordError: Bool = true
    ) -> Task<String?, Never> {
        runTeamCommand(["team-save", name, lead, worker], profileID: profileID, recordError: recordError)
    }

    @discardableResult
    func removeTeam(_ name: String, profileID: UUID) -> Task<String?, Never> {
        runTeamCommand(["team-remove", name], profileID: profileID, recordError: true)
    }

    func clearTeamError(for profileID: UUID) {
        teamErrorByProfile.removeValue(forKey: profileID)
    }

    private func runTeamCommand(
        _ action: [String], profileID: UUID, recordError: Bool
    ) -> Task<String?, Never> {
        if recordError { clearTeamError(for: profileID) }
        return Task { @MainActor [weak self] in
            guard let self else { return nil }
            let output = await self.runProfileCLI(action, profileID: profileID, serial: true)
            let error = output.status == 0 ? nil : (output.errorMessage ?? "\(action[0]) failed.")
            guard self.profile(id: profileID) != nil else { return error }
            if let error {
                if recordError { self.teamErrorByProfile[profileID] = error }
            }
            if error == nil || recordError {
                await self.refreshFallbackCatalog(for: profileID).value
            }
            return error
        }
    }

    // MARK: - CLI plumbing

    /// Run `pcode --profile-auth <action> --profile <ID>` off the main thread.
    /// Mutations (`serial`) run one at a time in the order they were made, so two
    /// quick clicks on one toggle can't land in the file in the wrong order.
    private static let mutationQueue = DispatchQueue(label: "pcode.profile-settings.mutations", qos: .userInitiated)

    private func runProfileCLI(
        _ action: [String], profileID: UUID, stdin: Data? = nil, serial: Bool = false
    ) async -> PCodeCLIOutput {
        let args = ["--profile-auth"] + action + ["--profile", profileID.uuidString]
        let runner = cliRunner
        let queue = serial ? Self.mutationQueue : DispatchQueue.global(qos: .userInitiated)
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: runner(args, stdin))
            }
        }
    }

    /// The real `PCodeCLIRunner`: `pcode` via the login-shell launch config.
    nonisolated static func runPcodeCLI(_ args: [String], stdin: Data?) -> PCodeCLIOutput {
        PCodeWorkspaceMode.awaitLoginShellCache(timeout: 3)
        let launch = PCodeWorkspaceMode.launchConfig(args, directory: NSHomeDirectory())
        return runSubprocess(command: launch.command, env: launch.env, stdin: stdin, timeout: 30)
    }

    /// The app's environment minus other profiles' credential paths, plus `env`.
    nonisolated private static func subprocessEnvironment(_ env: [String: String]) -> [String: String] {
        var merged = ProcessInfo.processInfo.environment.filter { key, _ in
            !credentialEnvKeys.contains(key)
        }
        merged.merge(env) { _, new in new }
        return merged
    }

    /// Run `/bin/sh -c "exec <command>"`. `stdin` bytes are written to its stdin
    /// pipe, which is then closed; without them stdin is /dev/null.
    nonisolated static func runSubprocess(
        command: String,
        env: [String: String],
        stdin: Data? = nil,
        timeout: TimeInterval = 20
    ) -> PCodeCLIOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "exec \(command)"]
        process.environment = subprocessEnvironment(env)
        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe = stdin.map { _ in Pipe() }
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = inPipe ?? FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return PCodeCLIOutput(stdout: "", stderr: "", status: launchFailedStatus)
        }

        let killer = DispatchWorkItem {
            if process.isRunning {
                process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: killer)
        defer { killer.cancel() }

        let group = DispatchGroup()
        var outData = Data()
        var errData = Data()
        if let stdin, let inPipe {
            // Written on its own queue so a child that doesn't read can't block us past the timeout.
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let writer = inPipe.fileHandleForWriting
                // A child that exits without reading must not SIGPIPE the app.
                _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
                try? writer.write(contentsOf: stdin)
                try? writer.close()
                group.leave()
            }
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        process.waitUntilExit()
        group.wait()
        return PCodeCLIOutput(
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? "",
            status: process.terminationStatus
        )
    }

    // MARK: - Parsing and validation

    /// Decode the last JSON object line of `stdout` (earlier lines may be progress output).
    nonisolated private static func decodeLastJSONLine<T: Decodable>(_ type: T.Type, from stdout: String) -> T? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        for line in stdout.components(separatedBy: .newlines).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { continue }
            if let value = try? decoder.decode(T.self, from: data) { return value }
        }
        return nil
    }

    nonisolated static func parseMCPStatusJSON(_ stdout: String) -> PCodeMCPStatus? {
        decodeLastJSONLine(PCodeMCPStatus.self, from: stdout)
    }

    nonisolated static func parseEnvListJSON(_ stdout: String) -> [PCodeProfileEnvVar]? {
        struct EnvList: Decodable { let vars: [PCodeProfileEnvVar] }
        return decodeLastJSONLine(EnvList.self, from: stdout)?.vars
    }

    nonisolated static func parseFallbackCatalogJSON(_ stdout: String) -> PCodeFallbackCatalog? {
        decodeLastJSONLine(PCodeFallbackCatalog.self, from: stdout)
    }

    /// All provider prefixes accepted by `pcode.models.PROVIDERS`.
    nonisolated static let knownProviderNames: Set<String> = [
        "alibaba", "anthropic", "antigravity", "azure", "bedrock", "bedrock-mantle",
        "cerebras", "claude", "crusoe", "deepseek", "fireworks", "github-copilot",
        "google", "google-cloud", "grok", "groq", "heroku", "moonshotai", "nebius", "ollama",
        "openai", "openai-chat", "openai-codex", "openai-responses", "openrouter",
        "ovhcloud", "sambanova", "snowflake", "together", "vercel", "vllm", "xai", "zai",
    ]

    /// Chain and team names: letters, digits, `_` or `-`, starting with a letter
    /// or digit; at most 64 characters.
    nonisolated static func isValidChainName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z"#, options: .regularExpression) != nil
    }

    /// Model team names follow the chain-name rule.
    nonisolated static func isValidTeamName(_ name: String) -> Bool {
        isValidChainName(name)
    }

    /// Valid rate-limit backup entry or team member: `provider:model`,
    /// `provider@profile:model`, `provider@*:model`, or `chain:NAME` (no
    /// whitespace, known provider). `team:NAME` is never valid here: teams can't
    /// be backups or members of another team.
    nonisolated static func isValidFallbackSpec(
        _ raw: String,
        knownProviders: Set<String>? = nil
    ) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == raw else { return false }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        if trimmed.hasPrefix("team:") { return false }
        if trimmed.hasPrefix("chain:") {
            return isValidChainName(String(trimmed.dropFirst("chain:".count)))
        }
        guard let colon = trimmed.firstIndex(of: ":") else { return false }
        let head = String(trimmed[..<colon])
        let model = String(trimmed[trimmed.index(after: colon)...])
        guard !head.isEmpty, !model.isEmpty else { return false }
        let providers = knownProviders ?? knownProviderNames
        if let at = head.firstIndex(of: "@") {
            let provider = String(head[..<at])
            let account = String(head[head.index(after: at)...])
            let validAccount = account == "*"
                || account.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z"#, options: .regularExpression) != nil
            return providers.contains(provider) && validAccount
        }
        return providers.contains(head)
    }

    nonisolated static let fallbackProviderLabels: [String: String] = [
        "claude": "Claude Code",
        "antigravity": "Antigravity",
        "grok": "Grok Build",
        "openai-codex": "OpenAI Codex",
        "anthropic": "Anthropic",
        "openai": "OpenAI",
        "google": "Google",
        "google-cloud": "Google Cloud",
    ]

    nonisolated static func formatFallbackDisplay(
        _ spec: String,
        catalog: PCodeFallbackCatalog? = nil
    ) -> (title: String, subtitle: String, isChain: Bool) {
        if spec.hasPrefix("chain:") {
            let name = String(spec.dropFirst("chain:".count))
            if let chain = catalog?.chains.first(where: { $0.name == name }), !chain.members.isEmpty {
                return (spec, chain.members.joined(separator: " → "), true)
            }
            return (spec, "Fallback chain", true)
        }
        guard let colon = spec.firstIndex(of: ":") else {
            return (spec, "", false)
        }
        let head = String(spec[..<colon])
        let model = String(spec[spec.index(after: colon)...])
        let provider: String
        let account: String?
        if let at = head.firstIndex(of: "@") {
            provider = String(head[..<at])
            account = String(head[head.index(after: at)...])
        } else {
            provider = head
            account = nil
        }
        let label = catalog?.providers[provider] ?? fallbackProviderLabels[provider] ?? provider
        let subtitle = account.map { "\(label) (@\($0))" } ?? label
        return (model, subtitle, false)
    }

    /// A team row: `team:NAME` over `lead → worker`.
    nonisolated static func formatTeamDisplay(_ team: PCodeModelTeamInfo) -> (title: String, subtitle: String) {
        (team.spec, "\(team.lead) → \(team.worker)")
    }

    /// MCP server names: a letter, then letters, digits, `_` or `-`; at most 32 characters.
    nonisolated static func isValidMCPServerName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z][A-Za-z0-9_-]{0,31}\z"#, options: .regularExpression) != nil
    }

    /// Environment variable names: `[A-Za-z_][A-Za-z0-9_]*`.
    nonisolated static func isValidEnvVarName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\z"#, options: .regularExpression) != nil
    }

    nonisolated private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    nonisolated static func parseAuthStatusJSON(_ stdout: String) -> [String: PCodeProviderAuthStatus]? {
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
                let canSignOut = value["can_sign_out"] as? Bool ?? signedIn
                result[key] = PCodeProviderAuthStatus(signedIn: signedIn, detail: detail, canSignOut: canSignOut)
            }
            return result
        }
        return nil
    }
}
