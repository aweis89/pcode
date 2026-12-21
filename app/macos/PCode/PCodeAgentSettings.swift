import Combine
import Darwin
import Foundation

/// How proactively sessions delegate work to sub-agents (`agents.json` -> `"usage"`).
enum PCodeAgentUsageMode: String, CaseIterable, Identifiable, Sendable {
    case off = "off"
    case auto = "auto"
    case prefer = "prefer"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: "Off"
        case .auto: "Auto"
        case .prefer: "Prefer"
        }
    }

    var summary: String {
        switch self {
        case .off:
            "Sub-agents stay off by default. Sessions can still override this with /agents."
        case .auto:
            "Use sub-agents when a task benefits from parallel or focused work."
        case .prefer:
            "Proactively delegate implementation, research, and review to sub-agents."
        }
    }

    static func parse(_ raw: Any?) -> Self? {
        guard let string = (raw as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !string.isEmpty
        else { return nil }
        return Self(rawValue: string)
    }
}

/// Which model sub-agent workers run on (`agents.json` -> `"model"`).
enum PCodeAgentWorkerModel: Equatable, Hashable, Sendable {
    case same
    case auto
    case fixed(String)

    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case same
        case auto
        case fixed

        var id: String { rawValue }

        var label: String {
            switch self {
            case .same: "Same as session"
            case .auto: "Automatic"
            case .fixed: "Fixed model"
            }
        }
    }

    var kind: Kind {
        switch self {
        case .same: .same
        case .auto: .auto
        case .fixed: .fixed
        }
    }

    var rawValue: String {
        switch self {
        case .same: "same"
        case .auto: "auto"
        case .fixed(let spec): spec
        }
    }

    var fixedSpec: String? {
        if case .fixed(let spec) = self { return spec }
        return nil
    }

    var displayLabel: String {
        switch self {
        case .same: "Same as session"
        case .auto: "Automatic"
        case .fixed(let spec): spec
        }
    }

    var shortLabel: String {
        switch self {
        case .same: return "Same"
        case .auto: return "Auto"
        case .fixed(let spec):
            let short = PCodeWorkerIdentity.shortName(spec)
            return short.isEmpty ? spec : short
        }
    }

    /// Decode a persisted `"model"` value from `agents.json`.
    /// Accepts `"same"`, `"auto"`, or any non-empty `provider:model` / `chain:NAME` spec
    /// (never `team:*` and never whitespace).
    init?(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == rawValue else { return nil }
        switch trimmed.lowercased() {
        case "same":
            self = .same
        case "auto":
            self = .auto
        default:
            guard PCodeAgentSettings.isStoredWorkerModelSpec(trimmed) else { return nil }
            self = .fixed(trimmed)
        }
    }
}

enum PCodeAgentSettingsError: LocalizedError, Equatable {
    case invalidFile(String)
    case invalidValue(String)
    case lockFailed(Int32)
    case writeFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidFile(let detail):
            "Could not parse agents.json: \(detail)"
        case .invalidValue(let key):
            "Invalid JSON value for agent setting '\(key)'."
        case .lockFailed(let code):
            "Could not lock agents.json: \(String(cString: strerror(code)))"
        case .writeFailed(let code):
            "Could not save agents.json: \(String(cString: strerror(code)))"
        }
    }
}

/// Global (`<config_dir>/agents.json`) and per-session (`<session_dir>/agents.json`)
/// sub-agent policy settings shared across Settings and Session UI.
///
/// Missing keys inherit from the next broader scope (session -> global -> built-in defaults).
/// Writes preserve unknown keys and never overwrite malformed files.
struct PCodeAgentSettings: Equatable, Sendable {
    enum Key {
        static let usage = "usage"
        static let model = "model"
        static let maxConcurrent = "max_concurrent"
        static let tokenBudget = "token_budget"
        static let allowedModels = "allowed_models"
        /// Global-only lead → worker pairings (`{"<lead spec>": "<worker spec>"}`).
        static let workers = "workers"
        /// Global-only effort for each lead's default workers (`{"<lead spec>": "low"}`).
        static let workerEfforts = "worker_efforts"

        static let all = [usage, model, maxConcurrent, tokenBudget, allowedModels, workers, workerEfforts]
    }

    static let filename = "agents.json"
    static let settingsTab = "agents"
    /// Posted with the written `agents.json` `URL` as `object` whenever `set`/`update` saves.
    static let didChange = Notification.Name("PCodeAgentSettingsDidChange")

    static let defaultUsage: PCodeAgentUsageMode = .auto
    static let defaultModel: PCodeAgentWorkerModel = .same
    static let defaultMaxConcurrent = 10
    static let defaultTokenBudget = 0
    static let defaultAllowedModels: [String] = []

    var usage: PCodeAgentUsageMode
    var model: PCodeAgentWorkerModel
    /// Maximum concurrent workers per session (`0` = unlimited).
    var maxConcurrent: Int
    /// Optional sub-agent token cap (`0` = unlimited).
    var tokenBudget: Int
    /// Optional hard restriction on exact worker model specs; empty means unrestricted.
    var allowedModels: [String]
    /// Lead spec → default worker spec. Only meaningful in the global file.
    var workers: [String: String] = [:]
    /// Lead spec → effort its default workers run at (`workerEffortLevels`, or `"default"`
    /// to pin "the worker model's own"). Only meaningful in the global file.
    var workerEfforts: [String: String] = [:]

    /// `worker_efforts` levels, low to high; unset (or `"default"`) is the model's own effort.
    static let workerEffortLevels = ["low", "medium", "high", "xhigh"]

    var hasExplicitUsage: Bool
    var hasExplicitModel: Bool
    var hasExplicitMaxConcurrent: Bool
    var hasExplicitTokenBudget: Bool
    var hasExplicitAllowedModels: Bool

    init(
        usage: PCodeAgentUsageMode = Self.defaultUsage,
        model: PCodeAgentWorkerModel = Self.defaultModel,
        maxConcurrent: Int = Self.defaultMaxConcurrent,
        tokenBudget: Int = Self.defaultTokenBudget,
        allowedModels: [String] = Self.defaultAllowedModels,
        hasExplicitUsage: Bool = false,
        hasExplicitModel: Bool = false,
        hasExplicitMaxConcurrent: Bool = false,
        hasExplicitTokenBudget: Bool = false,
        hasExplicitAllowedModels: Bool = false
    ) {
        self.usage = usage
        self.model = model
        self.maxConcurrent = max(0, maxConcurrent)
        self.tokenBudget = max(0, tokenBudget)
        self.allowedModels = allowedModels
        self.hasExplicitUsage = hasExplicitUsage
        self.hasExplicitModel = hasExplicitModel
        self.hasExplicitMaxConcurrent = hasExplicitMaxConcurrent
        self.hasExplicitTokenBudget = hasExplicitTokenBudget
        self.hasExplicitAllowedModels = hasExplicitAllowedModels
    }

    init(raw: [String: Any]) {
        if let parsedUsage = PCodeAgentUsageMode.parse(raw[Key.usage]) {
            self.usage = parsedUsage
            self.hasExplicitUsage = true
        } else {
            self.usage = Self.defaultUsage
            self.hasExplicitUsage = false
        }

        if let rawModel = raw[Key.model] as? String,
           let parsedModel = PCodeAgentWorkerModel(rawValue: rawModel)
        {
            self.model = parsedModel
            self.hasExplicitModel = true
        } else {
            self.model = Self.defaultModel
            self.hasExplicitModel = false
        }

        if let parsedConcurrent = Self.parseNonNegativeInt(raw[Key.maxConcurrent]) {
            self.maxConcurrent = parsedConcurrent
            self.hasExplicitMaxConcurrent = true
        } else {
            self.maxConcurrent = Self.defaultMaxConcurrent
            self.hasExplicitMaxConcurrent = false
        }

        if let parsedBudget = Self.parseNonNegativeInt(raw[Key.tokenBudget]) {
            self.tokenBudget = parsedBudget
            self.hasExplicitTokenBudget = true
        } else {
            self.tokenBudget = Self.defaultTokenBudget
            self.hasExplicitTokenBudget = false
        }

        if let rawAllowed = raw[Key.allowedModels] as? [Any] {
            var seen = Set<String>()
            var cleaned: [String] = []
            for entry in rawAllowed {
                guard let spec = entry as? String,
                      Self.isStoredWorkerModelSpec(spec),
                      seen.insert(spec).inserted
                else { continue }
                cleaned.append(spec)
            }
            self.allowedModels = cleaned
            self.hasExplicitAllowedModels = true
        } else {
            self.allowedModels = Self.defaultAllowedModels
            self.hasExplicitAllowedModels = false
        }

        self.workers = Self.parseWorkers(raw[Key.workers])
        self.workerEfforts = Self.parseWorkerEfforts(raw[Key.workerEfforts])
    }

    /// Valid `"worker_efforts"` entries, the same set the Python core keeps.
    static func parseWorkerEfforts(_ raw: Any?) -> [String: String] {
        guard let dict = raw as? [String: Any] else { return [:] }
        var result: [String: String] = [:]
        for (rawLead, value) in dict {
            let lead = rawLead.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let effort = value as? String, isPairingSpec(lead),
                  workerEffortLevels.contains(effort) || effort == "default" else { continue }
            result[lead] = effort
        }
        return result
    }

    /// The effort `lead`'s default workers run at on `worker` (nil: on the lead itself), or nil
    /// for the worker model's own. Mirrors the core's `agent_policy.worker_effort`: the lead's
    /// entry (matched like a pairing) applies only while `worker` is the paired one.
    func workerEffort(lead: String, worker: String?) -> String? {
        guard let key = Self.pairingKey(for: lead, in: workerEfforts),
              let effort = workerEfforts[key], effort != "default" else { return nil }
        let paired = Self.pairedWorker(for: lead, in: workers) ?? lead
        let runsOn = worker ?? lead
        return runsOn == paired && Self.takesWorkerEffort(runsOn) ? effort : nil
    }

    /// Whether workers on `spec` can run at a set effort: not a chain, whose members each
    /// have their own (the core's `worker_effort` skips chains too).
    static func takesWorkerEffort(_ spec: String) -> Bool { !spec.hasPrefix("chain:") }

    /// Save (or with `effort == nil`, clear) the effort `lead`'s default workers run at. Clearing
    /// pins `"default"` when another provider's entry for the same model would still apply, as
    /// `setPairing` pins `lead → lead`.
    static func setWorkerEffort(
        lead rawLead: String,
        effort: String?,
        directory: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        let lead = rawLead.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPairingSpec(lead) else { throw PCodeAgentSettingsError.invalidValue(Key.workerEfforts) }
        if let effort, !workerEffortLevels.contains(effort) {
            throw PCodeAgentSettingsError.invalidValue(Key.workerEfforts)
        }
        try update(directory: directory, environment: environment) { raw in
            var map = raw[Key.workerEfforts] as? [String: Any] ?? [:]
            map.removeValue(forKey: lead)
            if let effort {
                map[lead] = effort
            } else if let key = pairingKey(for: lead, in: parseWorkerEfforts(map)),
                      (map[key] as? String) != "default" {
                map[lead] = "default"
            }
            if map.isEmpty {
                raw.removeValue(forKey: Key.workerEfforts)
            } else {
                raw[Key.workerEfforts] = map
            }
        }
    }

    /// One step of a worker effort: up from Auto (nil) is High, down Low, as `/effort` steps;
    /// the ends clamp.
    static func steppedWorkerEffort(_ current: String?, up: Bool) -> String {
        let levels = workerEffortLevels
        guard let current, let index = levels.firstIndex(of: current) else { return up ? "high" : "low" }
        return levels[min(max(index + (up ? 1 : -1), 0), levels.count - 1)]
    }

    /// Valid `"workers"` entries (both sides `isPairingSpec`, trimmed), the same set the
    /// Python core keeps, so the app never shows a pairing the core ignores.
    static func parseWorkers(_ raw: Any?) -> [String: String] {
        guard let dict = raw as? [String: Any] else { return [:] }
        var result: [String: String] = [:]
        for (rawLead, value) in dict {
            guard let rawWorker = value as? String else { continue }
            let lead = rawLead.trimmingCharacters(in: .whitespacesAndNewlines)
            let worker = rawWorker.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isPairingSpec(lead), isPairingSpec(worker) else { continue }
            result[lead] = worker
        }
        return result
    }

    /// A pairing lead or worker: what the core's `validate_model_member` accepts, i.e.
    /// `provider:model`, `provider@profile:model`, `provider@*:model` for a known provider,
    /// or `chain:NAME`; never `team:*`, `same`, or `auto`.
    static func isPairingSpec(_ spec: String) -> Bool {
        PCodeProfileStore.isValidFallbackSpec(spec)
    }

    /// The pairing entry that applies to `lead`: an exact spec first, else one whose model
    /// name matches ignoring the provider (`claude:x` pairs `antigravity:x`). Ties go to the
    /// alphabetically first key so the answer never depends on dictionary order.
    static func pairingKey(for lead: String, in workers: [String: String]) -> String? {
        let trimmed = lead.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if workers[trimmed] != nil { return trimmed }
        let name = modelName(trimmed)
        guard !name.isEmpty else { return nil }
        return workers.keys.sorted().first { modelName($0) == name }
    }

    /// The paired worker for `lead`, per `pairingKey(for:in:)`.
    static func pairedWorker(for lead: String, in workers: [String: String]) -> String? {
        pairingKey(for: lead, in: workers).flatMap { workers[$0] }
    }

    /// The model part of a spec (`provider[@profile]:model` → `model`; `chain:NAME` stays whole,
    /// so chains only ever match exactly).
    static func modelName(_ spec: String) -> String {
        guard !spec.hasPrefix("chain:"), let colon = spec.firstIndex(of: ":") else { return "" }
        return String(spec[spec.index(after: colon)...])
    }

    /// Save (or with `worker == nil`, clear) the global pairing for `lead`. Clearing writes an
    /// explicit `lead → lead` entry when a provider-insensitive pairing would otherwise still
    /// apply, so "Same as lead" always wins for the lead the user picked.
    static func setPairing(
        lead rawLead: String,
        worker rawWorker: String?,
        directory: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        let lead = rawLead.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPairingSpec(lead) else { throw PCodeAgentSettingsError.invalidValue(Key.workers) }
        let worker = rawWorker?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let worker, !isPairingSpec(worker) {
            throw PCodeAgentSettingsError.invalidValue(Key.workers)
        }
        try update(directory: directory, environment: environment) { raw in
            // Keep entries we don't understand (a future format) rather than dropping them.
            var map = raw[Key.workers] as? [String: Any] ?? [:]
            map.removeValue(forKey: lead)
            if let worker, worker != lead {
                map[lead] = worker
            } else if let fallback = pairedWorker(for: lead, in: parseWorkers(map)), fallback != lead {
                map[lead] = lead
            }
            if map.isEmpty {
                raw.removeValue(forKey: Key.workers)
            } else {
                raw[Key.workers] = map
            }
        }
    }

    var isModelRestricted: Bool { !allowedModels.isEmpty }

    var hasAnyExplicitSetting: Bool {
        hasExplicitUsage
            || hasExplicitModel
            || hasExplicitMaxConcurrent
            || hasExplicitTokenBudget
            || hasExplicitAllowedModels
            || !workers.isEmpty
            || !workerEfforts.isEmpty
    }

    /// True when a fixed worker model is configured and excluded by `allowedModels`.
    var fixedModelOutsideAllowedList: Bool {
        guard case .fixed(let spec) = model, !allowedModels.isEmpty else { return false }
        return !allowedModels.contains(spec)
    }

    // MARK: - File Path & Shared Raw API

    /// Location of `agents.json`: `<directory>/agents.json`, or `<config_dir>/agents.json` when `nil`.
    static func url(directory: URL? = nil) -> URL {
        url(directory: directory, environment: ProcessInfo.processInfo.environment)
    }

    static func url(directory: URL? = nil, environment: [String: String]) -> URL {
        let base = directory ?? PCodeProfileStore.defaultConfigDirURL(env: environment)
        return base.appendingPathComponent(filename)
    }

    /// Read raw `agents.json` settings (`directory == nil` reads global config).
    /// Returns an empty dictionary if the file does not exist or cannot be parsed.
    static func read(directory: URL? = nil) -> [String: Any] {
        read(directory: directory, environment: ProcessInfo.processInfo.environment)
    }

    static func read(directory: URL? = nil, environment: [String: String]) -> [String: Any] {
        (try? readStrict(directory: directory, environment: environment)) ?? [:]
    }

    /// Read raw `agents.json` settings, throwing if an existing file is unreadable or malformed.
    /// Returns `[:]` when the file does not exist.
    static func readStrict(directory: URL? = nil) throws -> [String: Any] {
        try readStrict(directory: directory, environment: ProcessInfo.processInfo.environment)
    }

    static func readStrict(directory: URL? = nil, environment: [String: String]) throws -> [String: Any] {
        let target = url(directory: directory, environment: environment)
        let data: Data
        do {
            data = try Data(contentsOf: target)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
                return [:]
            }
            throw error
        }
        return try parseObject(data)
    }

    /// Set or clear (`value == nil`) one key in `agents.json` (`directory == nil` updates global config).
    /// Unknown keys are preserved; malformed existing files throw rather than being overwritten.
    static func set(_ key: String, value: Any?, directory: URL? = nil) throws {
        try set(key, value: value, directory: directory, environment: ProcessInfo.processInfo.environment)
    }

    static func set(
        _ key: String,
        value: Any?,
        directory: URL? = nil,
        environment: [String: String]
    ) throws {
        if let value, !JSONSerialization.isValidJSONObject([key: value]) {
            throw PCodeAgentSettingsError.invalidValue(key)
        }
        let target = url(directory: directory, environment: environment)
        if value == nil && !FileManager.default.fileExists(atPath: target.path) {
            return
        }
        try update(directory: directory, environment: environment) { raw in
            if let value {
                raw[key] = value
            } else {
                raw.removeValue(forKey: key)
            }
        }
    }

    /// Atomically mutate `agents.json` under an exclusive file lock while preserving untouched keys.
    static func update(
        directory: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        _ mutate: (inout [String: Any]) throws -> Void
    ) throws {
        let target = url(directory: directory, environment: environment)
        let dir = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let lockPath = target.path + ".lock"
        let lockFD = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard lockFD >= 0 else {
            throw PCodeAgentSettingsError.lockFailed(errno)
        }
        defer { Darwin.close(lockFD) }
        try acquireFlock(fd: lockFD, timeout: 5)
        defer { _ = flock(lockFD, LOCK_UN) }

        let existed = FileManager.default.fileExists(atPath: target.path)
        var raw: [String: Any] = [:]
        if existed {
            let existing = try Data(contentsOf: target)
            raw = try parseObject(existing)
        }

        try mutate(&raw)

        if !existed && raw.isEmpty {
            return
        }

        guard JSONSerialization.isValidJSONObject(raw) else {
            throw PCodeAgentSettingsError.invalidValue("agents.json")
        }
        var payload = try JSONSerialization.data(
            withJSONObject: raw,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        payload.append(0x0A)

        let tempURL = dir.appendingPathComponent(".\(filename).\(UUID().uuidString).tmp")
        let tempFD = Darwin.open(
            tempURL.path,
            O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard tempFD >= 0 else {
            throw PCodeAgentSettingsError.writeFailed(errno)
        }
        var renamed = false
        defer {
            if !renamed {
                _ = Darwin.unlink(tempURL.path)
            }
        }
        _ = fchmod(tempFD, mode_t(0o600))
        var writeErrno: Int32 = 0
        let written: Bool = payload.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return true }
            var remaining = bytes.count
            var offset = 0
            while remaining > 0 {
                let count = Darwin.write(tempFD, base.advanced(by: offset), remaining)
                if count > 0 {
                    offset += count
                    remaining -= count
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    writeErrno = count == 0 ? EIO : errno
                    return false
                }
            }
            return true
        }
        let closeResult = Darwin.close(tempFD)
        guard written else {
            throw PCodeAgentSettingsError.writeFailed(writeErrno)
        }
        guard closeResult == 0 else {
            throw PCodeAgentSettingsError.writeFailed(errno)
        }
        guard Darwin.rename(tempURL.path, target.path) == 0 else {
            throw PCodeAgentSettingsError.writeFailed(errno)
        }
        renamed = true

        NotificationCenter.default.post(name: didChange, object: target)
    }

    // MARK: - Typed Load & Inheritance

    static func load(directory: URL? = nil) -> PCodeAgentSettings {
        PCodeAgentSettings(raw: read(directory: directory))
    }

    static func load(directory: URL? = nil, environment: [String: String]) -> PCodeAgentSettings {
        PCodeAgentSettings(raw: read(directory: directory, environment: environment))
    }

    /// Merge raw global and session dictionaries: missing keys in `session` inherit from `global`.
    static func effectiveRaw(global: [String: Any], session: [String: Any]) -> [String: Any] {
        var merged = global
        for (key, value) in session where !(value is NSNull) {
            merged[key] = value
        }
        return merged
    }

    /// Resolve the effective settings for a session directory overlaid on global settings.
    static func loadEffective(sessionDirectory: URL?, globalDirectory: URL? = nil) -> PCodeAgentSettings {
        loadEffective(
            sessionDirectory: sessionDirectory,
            globalDirectory: globalDirectory,
            environment: ProcessInfo.processInfo.environment
        )
    }

    static func loadEffective(
        sessionDirectory: URL?,
        globalDirectory: URL? = nil,
        environment: [String: String]
    ) -> PCodeAgentSettings {
        let globalRaw = read(directory: globalDirectory, environment: environment)
        guard let sessionDirectory else {
            return PCodeAgentSettings(raw: globalRaw)
        }
        let sessionRaw = read(directory: sessionDirectory, environment: environment)
        return PCodeAgentSettings(raw: effectiveRaw(global: globalRaw, session: sessionRaw))
    }

    // MARK: - Validation & Formatting

    /// Strict validation for user-entered worker model specs (`provider:model`,
    /// `provider@profile:model`, `provider@*:model`, or `chain:NAME`). Rejects `team:*`,
    /// whitespace, and unknown providers.
    static func isValidWorkerModelSpec(
        _ raw: String,
        knownProviders: Set<String>? = nil
    ) -> Bool {
        PCodeProfileStore.isValidFallbackSpec(raw, knownProviders: knownProviders)
    }

    /// Lenient validation when reading already-persisted specs from disk so future providers
    /// are preserved, while still rejecting whitespace, `team:*`, and malformed specs.
    static func isStoredWorkerModelSpec(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == raw else { return false }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("team:") { return false }
        if lowered.hasPrefix("chain:") {
            guard trimmed.hasPrefix("chain:") else { return false }
            return PCodeProfileStore.isValidChainName(String(trimmed.dropFirst("chain:".count)))
        }
        guard let colon = trimmed.firstIndex(of: ":") else { return false }
        let head = trimmed[..<colon]
        let model = trimmed[trimmed.index(after: colon)...]
        guard !head.isEmpty, !model.isEmpty else { return false }
        if let at = head.firstIndex(of: "@") {
            let provider = head[..<at]
            let account = head[head.index(after: at)...]
            guard !provider.isEmpty, !account.isEmpty else { return false }
        }
        return true
    }

    /// Parse human-entered token budgets such as `"0"`, `"unlimited"`, `"250000"`, `"250k"`, or `"1.5m"`.
    static func parseTokenBudget(_ text: String) -> Int? {
        let cleaned = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: ",", with: "")
        if cleaned.isEmpty || cleaned == "0" || cleaned == "off" || cleaned == "none" || cleaned == "unlimited" {
            return 0
        }
        let scale: Double
        let numberPart: String
        if cleaned.hasSuffix("k") {
            scale = 1_000
            numberPart = String(cleaned.dropLast())
        } else if cleaned.hasSuffix("m") {
            scale = 1_000_000
            numberPart = String(cleaned.dropLast())
        } else {
            scale = 1
            numberPart = cleaned
        }
        guard !numberPart.isEmpty, !numberPart.hasPrefix("-"), !numberPart.hasPrefix("+") else {
            return nil
        }
        if scale == 1 {
            guard numberPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(numberPart), value >= 0
            else { return nil }
            return value
        }
        // Reject scientific notation or stray letters like "1e5k".
        guard numberPart.allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == "." }),
              numberPart.filter({ $0 == "." }).count <= 1,
              let parsed = Double(numberPart),
              parsed.isFinite, parsed >= 0
        else { return nil }
        let scaled = (parsed * scale).rounded()
        guard scaled.isFinite, scaled >= 0, scaled <= Double(Int.max) else { return nil }
        return Int(scaled)
    }

    /// Compact editable form (`""` for unlimited, `"250k"`, `"1.5M"`, or exact integer)
    /// that round-trips cleanly through `parseTokenBudget`.
    static func formatTokenBudget(_ tokens: Int) -> String {
        guard tokens > 0 else { return "" }
        if tokens % 1_000_000 == 0 {
            return "\(tokens / 1_000_000)M"
        }
        if tokens >= 1_000_000, tokens % 100_000 == 0 {
            let whole = tokens / 1_000_000
            let tenths = (tokens % 1_000_000) / 100_000
            return "\(whole).\(tenths)M"
        }
        if tokens % 1_000 == 0 {
            return "\(tokens / 1_000)k"
        }
        return "\(tokens)"
    }

    /// Human-readable display label for summaries and menus.
    static func displayTokenBudget(_ tokens: Int) -> String {
        guard tokens > 0 else { return "Unlimited" }
        return formatTokenBudget(tokens)
    }

    /// Map legacy saved Settings tab tags (such as `"routing"`) to their current tab.
    static func normalizedSettingsTab(_ tab: String) -> String {
        tab == "routing" ? settingsTab : tab
    }

    // MARK: - Internal Helpers

    private static func acquireFlock(fd: Int32, timeout: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return
            }
            let code = errno
            if code == EINTR { continue }
            if code != EWOULDBLOCK {
                throw PCodeAgentSettingsError.lockFailed(code)
            }
            if Date() >= deadline {
                throw PCodeAgentSettingsError.lockFailed(ETIMEDOUT)
            }
            usleep(10_000)
        }
    }

    private static func parseObject(_ data: Data) throws -> [String: Any] {
        let obj: Any
        do {
            obj = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw PCodeAgentSettingsError.invalidFile(error.localizedDescription)
        }
        guard let dict = obj as? [String: Any] else {
            throw PCodeAgentSettingsError.invalidFile("expected a JSON object")
        }
        return dict
    }

    private static func parseNonNegativeInt(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let value = number.doubleValue
        guard value.isFinite,
              value >= 0,
              value.rounded(.towardZero) == value,
              value <= Double(Int.max)
        else { return nil }
        return Int(value)
    }
}

/// Observable store for global sub-agent settings (`<config_dir>/agents.json`).
/// Never writes on init or reload and never opts into cross-provider routing implicitly.
@MainActor
final class PCodeAgentSettingsStore: ObservableObject {
    static let shared = PCodeAgentSettingsStore()

    @Published private(set) var settings: PCodeAgentSettings
    @Published private(set) var errorMessage: String?

    let directory: URL?
    private let environment: [String: String]?
    private var observer: AnyCancellable?

    init(directory: URL? = nil, environment: [String: String]? = nil) {
        self.directory = directory
        self.environment = environment
        let env = environment ?? ProcessInfo.processInfo.environment
        do {
            let raw = try PCodeAgentSettings.readStrict(directory: directory, environment: env)
            self.settings = PCodeAgentSettings(raw: raw)
            self.errorMessage = nil
        } catch {
            self.settings = PCodeAgentSettings()
            self.errorMessage = error.localizedDescription
        }

        let targetURL = PCodeAgentSettings.url(directory: directory, environment: env).standardizedFileURL
        observer = NotificationCenter.default.publisher(for: PCodeAgentSettings.didChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let self else { return }
                if let changed = notification.object as? URL,
                   changed.standardizedFileURL != targetURL
                {
                    return
                }
                self.reload()
            }
    }

    private var activeEnvironment: [String: String] {
        environment ?? ProcessInfo.processInfo.environment
    }

    func reload() {
        do {
            let raw = try PCodeAgentSettings.readStrict(directory: directory, environment: activeEnvironment)
            let parsed = PCodeAgentSettings(raw: raw)
            if settings != parsed { settings = parsed }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setUsage(_ mode: PCodeAgentUsageMode) {
        persist(key: PCodeAgentSettings.Key.usage, value: mode.rawValue)
    }

    func setModel(_ model: PCodeAgentWorkerModel, knownProviders: Set<String>? = nil) {
        if case .fixed(let spec) = model {
            guard PCodeAgentSettings.isValidWorkerModelSpec(spec, knownProviders: knownProviders) else {
                return
            }
        }
        persist(key: PCodeAgentSettings.Key.model, value: model.rawValue)
    }

    func clearModel() {
        persist(key: PCodeAgentSettings.Key.model, value: nil)
    }

    func setMaxConcurrent(_ value: Int) {
        persist(key: PCodeAgentSettings.Key.maxConcurrent, value: max(0, value))
    }

    func setTokenBudget(_ value: Int) {
        persist(key: PCodeAgentSettings.Key.tokenBudget, value: max(0, value))
    }

    /// Save (or with `nil`, clear) the worker paired with `lead` in global `agents.json`.
    func setPairing(lead: String, worker: String?) {
        do {
            try PCodeAgentSettings.setPairing(
                lead: lead, worker: worker, directory: directory, environment: activeEnvironment)
            reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Save (nil clears) the effort `lead`'s default workers run at.
    func setWorkerEffort(lead: String, effort: String?) {
        do {
            try PCodeAgentSettings.setWorkerEffort(
                lead: lead, effort: effort, directory: directory, environment: activeEnvironment)
            reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Drop a pairing entry, and its lead's worker effort, exactly as stored (Settings' remove
    /// button), with no fallback entry.
    func removePairing(lead: String) {
        guard settings.workers[lead] != nil || settings.workerEfforts[lead] != nil else { return }
        do {
            try PCodeAgentSettings.update(directory: directory, environment: activeEnvironment) { raw in
                for key in [PCodeAgentSettings.Key.workers, PCodeAgentSettings.Key.workerEfforts] {
                    var map = raw[key] as? [String: Any] ?? [:]
                    map.removeValue(forKey: lead)
                    if map.isEmpty {
                        raw.removeValue(forKey: key)
                    } else {
                        raw[key] = map
                    }
                }
            }
            reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func addAllowedModel(_ spec: String, knownProviders: Set<String>? = nil) -> Bool {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PCodeAgentSettings.isValidWorkerModelSpec(trimmed, knownProviders: knownProviders),
              !settings.allowedModels.contains(trimmed)
        else { return false }
        var next = settings.allowedModels
        next.append(trimmed)
        persist(key: PCodeAgentSettings.Key.allowedModels, value: next)
        return errorMessage == nil
    }

    func removeAllowedModel(_ spec: String) {
        let next = settings.allowedModels.filter { $0 != spec }
        guard next != settings.allowedModels else { return }
        persist(key: PCodeAgentSettings.Key.allowedModels, value: next.isEmpty ? nil : next)
    }

    func clearAllowedModels() {
        guard !settings.allowedModels.isEmpty || settings.hasExplicitAllowedModels else { return }
        persist(key: PCodeAgentSettings.Key.allowedModels, value: nil)
    }

    /// Clear managed keys in `agents.json` back to built-in defaults while preserving unknown keys.
    /// Does not modify `implementation-routing.json`.
    func resetDefaults() {
        let target = PCodeAgentSettings.url(directory: directory, environment: activeEnvironment)
        guard FileManager.default.fileExists(atPath: target.path) else {
            reload()
            return
        }
        do {
            try PCodeAgentSettings.update(directory: directory, environment: activeEnvironment) { raw in
                for key in PCodeAgentSettings.Key.all {
                    raw.removeValue(forKey: key)
                }
            }
            reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func persist(key: String, value: Any?) {
        do {
            try PCodeAgentSettings.set(key, value: value, directory: directory, environment: activeEnvironment)
            reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
