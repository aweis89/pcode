import Foundation

/// Disk-seeded initial state for a native composer session or closed-session Peek,
/// mirroring `pcode.preferences` and `pcode.mcp` so the composer toolbar renders
/// fully populated on frame 1 before `pcode --host` finishes booting.
struct SessionSeed: Equatable {
    var model: String = ""
    var rateLimitFallbackFrom: String = ""
    var servedModel: String = ""
    var team: ModelTeamInfo? = nil
    /// Set when Auto chose `model`, or will once the session starts.
    var auto: AutoPickInfo? = nil
    var effort: String = ""
    var context: String = ""
    var sandbox: SandboxState = SandboxState()
    var sendMode: String = "steering"
    var mcp: MCPState? = nil
    var showThinking: Bool = false

    private static let validEfforts: Set<String> = ["low", "medium", "high", "xhigh", "default"]
    private static let validSendModes: Set<String> = ["steering", "queue", "interrupt"]
    private static let profileScopedSettings: Set<String> = [
        "model",
        "model_providers",
        "advisor_model",
        "subagent_models",
        "team",
        "auto_model",
    ]
    private static let userOnlySettings: Set<String> = [
        "project_extensions",
        "trusted_projects",
        "folder_trust",
        "extension_dirs",
        "extensions_off",
        "extensions_on",
        "sandbox",
    ]
    private static let trustedProjectOnlySettings: Set<String> = [
        "model",
        "advisor_model",
        "subagent_models",
        "team",
        "auto_model",
        "effort",
    ]

    /// Resolve every disk-seeded composer field for `directory` (and optional saved session `info`).
    static func load(
        directory: String,
        projectPath: String? = nil,
        info: SessionInfo? = nil,
        followsAuto: Bool = true,
        configDir: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isFolderTrusted: ((String) -> Bool)? = nil
    ) -> SessionSeed {
        let cfgDir = configDir ?? ProfileStore.defaultConfigDirURL(env: environment)
        let fallbackDir = projectPath ?? info?.projectPath ?? directory
        let effectiveDir = FileManager.default.fileExists(atPath: directory) ? directory : fallbackDir
        let profile = resolveProfile(forPath: fallbackDir, configDir: cfgDir)
        let trustCheck = isFolderTrusted ?? { FolderTrust.shared.isTrusted($0) }
        let trusted = trustCheck(effectiveDir)

        let userPrefs = readJSONDict(cfgDir.appendingPathComponent("preferences.json"))
        let profilePrefs: [String: Any] = profile.isDefault
            ? [:]
            : readJSONDict(profileDirURL(profile.id, configDir: cfgDir).appendingPathComponent("preferences.json"))
        let projectPrefs = readJSONDict(
            URL(fileURLWithPath: effectiveDir, isDirectory: true)
                .appendingPathComponent(".pcode/preferences.json")
        )

        let merged = mergePreferences(
            user: userPrefs,
            profile: profilePrefs,
            project: projectPrefs,
            projectTrusted: trusted
        )

        var model = resolveModel(
            savedModel: info?.model,
            mergedPrefs: merged
        )
        var team: ModelTeamInfo? = nil
        var auto = info?.model == model ? info?.auto : nil
        if followsAuto, info == nil, merged["auto_model"] as? String == "on" {
            // Which model is only known once the host has read the subscriptions.
            model = AutoPickInfo.spec
            auto = .undecided
        } else if model.hasPrefix("team:") {
            let teamName = String(model.dropFirst("team:".count))
            if let resolved = ModelTeamInfo.loadTeamsFromDisk(
                configDir: cfgDir,
                environment: environment
            ).first(where: { $0.name == teamName }) {
                team = resolved
                model = resolved.lead
            }
        } else if let info {
            if let savedTeam = info.team, info.model == model {
                team = savedTeam
            }
        } else if let rawTeam = (merged["team"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawTeam.isEmpty {
            let mergedModel = (merged["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if model == mergedModel || model.isEmpty {
                if let resolved = ModelTeamInfo.loadTeamsFromDisk(
                    configDir: cfgDir,
                    environment: environment
                ).first(where: { $0.name == rawTeam }) {
                    team = resolved
                    model = resolved.lead
                }
            }
        }
        let rateLimitFallbackFrom = (info?.model == model) ? (info?.rateLimitFallbackFrom ?? "") : ""
        let servedModel = (info?.model == model) ? (info?.servedModel ?? "") : ""
        let effort = resolveEffort(
            forModel: model,
            picked: info?.model == model ? info?.effort : nil,
            userPrefs: userPrefs,
            projectPrefs: projectPrefs,
            mergedPrefs: merged,
            projectTrusted: trusted
        )
        let context = normalizeContext(info?.context)
        let sandbox = SandboxState.fromPreferences(userPrefs)
        let rawSendMode = (merged["send_mode"] as? String) ?? ""
        let sendMode = validSendModes.contains(rawSendMode) ? rawSendMode : "steering"
        let mcp = loadMCP(
            profile: profile,
            configDir: cfgDir,
            environment: environment
        )
        // `merged` already includes user preferences; Python's unset default ("activity-panel") shows thinking.
        let showThinking = ThinkingVisibility.isShown(optionalMode: merged["show_thinking"] as? String) ?? false

        return SessionSeed(
            model: model,
            rateLimitFallbackFrom: rateLimitFallbackFrom,
            servedModel: servedModel,
            team: team,
            auto: auto,
            effort: effort,
            context: context,
            sandbox: sandbox,
            sendMode: sendMode,
            mcp: mcp,
            showThinking: showThinking
        )
    }

    /// Resolve the effort label for `model` alone (used when switching models before host attach).
    static func effort(
        forModel model: String,
        workspace: String,
        projectPath: String? = nil,
        configDir: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isFolderTrusted: ((String) -> Bool)? = nil
    ) -> String {
        let cfgDir = configDir ?? ProfileStore.defaultConfigDirURL(env: environment)
        let fallbackDir = projectPath ?? workspace
        let effectiveDir = FileManager.default.fileExists(atPath: workspace) ? workspace : fallbackDir
        let profile = resolveProfile(forPath: fallbackDir, configDir: cfgDir)
        let trustCheck = isFolderTrusted ?? { FolderTrust.shared.isTrusted($0) }
        let trusted = trustCheck(effectiveDir)
        let userPrefs = readJSONDict(cfgDir.appendingPathComponent("preferences.json"))
        let profilePrefs: [String: Any] = profile.isDefault
            ? [:]
            : readJSONDict(profileDirURL(profile.id, configDir: cfgDir).appendingPathComponent("preferences.json"))
        let projectPrefs = readJSONDict(
            URL(fileURLWithPath: effectiveDir, isDirectory: true)
                .appendingPathComponent(".pcode/preferences.json")
        )
        let merged = mergePreferences(
            user: userPrefs,
            profile: profilePrefs,
            project: projectPrefs,
            projectTrusted: trusted
        )
        return resolveEffort(
            forModel: model,
            userPrefs: userPrefs,
            projectPrefs: projectPrefs,
            mergedPrefs: merged,
            projectTrusted: trusted
        )
    }

    // MARK: - Resolution helpers

    static func normalizeContext(_ raw: String?) -> String {
        guard let raw else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return trimmed
            .replacingOccurrences(of: "^·\\s*", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func supportsPersistentEffort(model: String) -> Bool {
        let (provider, name) = SessionMetadataDisplay.splitModel(model.lowercased())
        let base = provider?.prefix { $0 != "@" }
        guard base == "openai" || base == "openai-codex" else { return false }
        return name.range(of: #"^gpt-6\.3-astra(-[0-9]{4}-[0-9]{2}-[0-9]{2})?$"#, options: .regularExpression) != nil
    }

    /// Mirrors `pcode.preferences.effort_setting` conservatively so non-reasoning models
    /// do not flash an effort pill before the host reconciles the exact model profile.
    static func supportsEffort(model raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let colon = trimmed.firstIndex(of: ":") else { return false }
        let rawProvider = String(trimmed[..<colon])
        let provider = rawProvider.split(separator: "@", maxSplits: 1).first.map(String.init) ?? rawProvider
        let name = String(trimmed[trimmed.index(after: colon)...])
        guard !provider.isEmpty, !name.isEmpty else { return false }

        switch provider {
        case "openai", "openai-chat", "openai-responses", "openai-codex":
            return true
        case "antigravity", "grok":
            return true
        case "anthropic", "claude":
            if name.contains("haiku") { return false }
            if name.contains("fable") || name.contains("mythos") { return true }
            if let range = name.range(of: #"opus-(\d+)[.-](\d+)"#, options: .regularExpression) {
                return matchesMinVersion(String(name[range]), prefix: "opus-", minMajor: 4, minMinor: 5)
            }
            if let range = name.range(of: #"sonnet-(\d+)[.-](\d+)"#, options: .regularExpression) {
                return matchesMinVersion(String(name[range]), prefix: "sonnet-", minMajor: 4, minMinor: 6)
            }
            return false
        case "google", "google-cloud":
            if name.hasPrefix("gemini-2.5") || name.hasPrefix("gemini-3") || name.hasPrefix("gemini-4") {
                return true
            }
            return false
        default:
            return false
        }
    }

    private static func matchesMinVersion(
        _ match: String,
        prefix: String,
        minMajor: Int,
        minMinor: Int
    ) -> Bool {
        let rest = match.dropFirst(prefix.count)
        let parts = rest.split { $0 == "-" || $0 == "." }
        guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1]) else {
            return false
        }
        return major > minMajor || (major == minMajor && minor >= minMinor)
    }

    private static func resolveModel(
        savedModel: String?,
        mergedPrefs: [String: Any]
    ) -> String {
        if let saved = savedModel?.trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty {
            return saved
        }
        if let prefModel = (mergedPrefs["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !prefModel.isEmpty {
            return prefModel
        }
        return ""
    }

    private static func resolveEffort(
        forModel model: String,
        picked: String? = nil,
        userPrefs: [String: Any],
        projectPrefs: [String: Any],
        mergedPrefs: [String: Any],
        projectTrusted: Bool
    ) -> String {
        guard !model.isEmpty else { return "" }
        guard supportsEffort(model: model) else { return "n/a" }

        if let picked, validEfforts.contains(picked) { return picked }
        var efforts = extractModelEfforts(userPrefs)
        if projectTrusted {
            for (k, v) in extractModelEfforts(projectPrefs) {
                efforts[k] = v
            }
        }
        if let specific = efforts[model] {
            return specific
        }
        if let shared = (mergedPrefs["effort"] as? String)?.lowercased(), validEfforts.contains(shared) {
            return shared
        }
        return "default"
    }

    private static func extractModelEfforts(_ prefs: [String: Any]) -> [String: String] {
        guard let raw = prefs["model_efforts"] as? [String: Any] else { return [:] }
        var result: [String: String] = [:]
        for (model, value) in raw {
            if let str = (value as? String)?.lowercased(), validEfforts.contains(str) {
                result[model] = str
            }
        }
        return result
    }

    private static func isValidPreferenceValue(_ value: Any, forKey key: String) -> Bool {
        switch key {
        case "model", "team":
            guard let str = value as? String else { return false }
            return !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case "auto_model":
            return ["on", "off"].contains(value as? String)
        case "effort":
            guard let str = value as? String else { return false }
            return validEfforts.contains(str.lowercased())
        case "send_mode":
            guard let str = value as? String else { return false }
            return validSendModes.contains(str)
        case "show_thinking":
            return ThinkingVisibility.isShown(optionalMode: value as? String) != nil
        default:
            return true
        }
    }

    private static func mergePreferences(
        user: [String: Any],
        profile: [String: Any],
        project: [String: Any],
        projectTrusted: Bool
    ) -> [String: Any] {
        var merged: [String: Any] = [:]
        for (key, value) in user where isValidPreferenceValue(value, forKey: key) {
            merged[key] = value
        }
        if let profileModel = profile["model"] as? String,
           isValidPreferenceValue(profileModel, forKey: "model"),
           !profile.keys.contains("team") {
            merged.removeValue(forKey: "team")
        }
        if profile["model"] is String || profile["team"] is String {
            merged.removeValue(forKey: "auto_model")
        }
        for key in profileScopedSettings where profile.keys.contains(key) {
            if profile[key] is NSNull {
                merged.removeValue(forKey: key)
            } else if let str = profile[key] as? String, isValidPreferenceValue(str, forKey: key) {
                merged[key] = str
            }
        }
        var allowedProject: [String: Any] = [:]
        for (key, value) in project {
            if userOnlySettings.contains(key) || key.hasPrefix("email_") { continue }
            if !projectTrusted && trustedProjectOnlySettings.contains(key) { continue }
            guard isValidPreferenceValue(value, forKey: key) else { continue }
            allowedProject[key] = value
        }
        if allowedProject["model"] != nil && allowedProject["team"] == nil {
            merged.removeValue(forKey: "team")
        }
        if allowedProject["model"] != nil || allowedProject["team"] != nil {
            merged.removeValue(forKey: "auto_model")
        }
        for (key, value) in allowedProject {
            merged[key] = value
        }
        return merged
    }

    private static func resolveProfile(forPath path: String?, configDir: URL) -> Profile {
        let profilesURL = configDir.appendingPathComponent("profiles.json")
        return ProfileStore.load(from: profilesURL).resolve(forPath: path).profile
    }

    private static func profileDirURL(_ id: UUID, configDir: URL) -> URL {
        configDir
            .appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    }

    private static func loadMCP(
        profile: Profile,
        configDir: URL,
        environment: [String: String]
    ) -> MCPState? {
        let mcpURL: URL
        if let override = environment["PCODE_MCP_CONFIG"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            mcpURL = URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        } else {
            mcpURL = configDir.appendingPathComponent("mcp.json")
        }
        guard FileManager.default.fileExists(atPath: mcpURL.path) else { return nil }
        let rawConfig = readJSONDict(mcpURL)
        guard let rawServers = rawConfig["mcpServers"] as? [String: Any], !rawServers.isEmpty else {
            return nil
        }

        var overrides: [String: Bool] = [:]
        if !profile.isDefault {
            let defaultsURL = profileDirURL(profile.id, configDir: configDir)
                .appendingPathComponent("mcp-defaults.json")
            let rawDefaults = readJSONDict(defaultsURL)
            if let map = rawDefaults["servers"] as? [String: Any] {
                for (name, val) in map {
                    if let boolVal = val as? Bool { overrides[name] = boolVal }
                }
            }
        }

        let servers: [MCPServerState] = rawServers.keys.sorted().compactMap { name in
            guard let entry = rawServers[name] as? [String: Any] else { return nil }
            let defaultOn: Bool
            let defaultSource: String
            if let override = overrides[name] {
                defaultOn = override
                defaultSource = "profile"
            } else {
                defaultOn = (entry["enabled"] as? Bool) == true
                defaultSource = "global"
            }
            let transport = entry["command"] != nil ? "stdio" : "http"
            let url = (entry["url"] as? String) ?? ""
            let description = (entry["description"] as? String) ?? ""
            let oauth = (entry["auth"] as? String) == "oauth"
            return MCPServerState(
                name: name,
                enabled: defaultOn,
                defaultOn: defaultOn,
                defaultSource: defaultSource,
                transport: transport,
                url: url,
                description: description,
                oauth: oauth,
                enabling: false,
                needsSignIn: false,
                error: "",
                configured: true
            )
        }
        guard !servers.isEmpty else { return nil }
        return MCPState(
            available: true,
            locked: false,
            canEditDefaults: true,
            configPath: mcpURL.path,
            configError: "",
            busy: false,
            enablingDefaults: false,
            status: "",
            servers: servers
        )
    }

    private static func readJSONDict(_ url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return obj
    }
}
