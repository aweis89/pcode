import Combine
import CryptoKit
import Foundation

/// A single extra (forward-compatible) frontmatter field preserved on round-trip.
struct PCodeTaskExtraField: Equatable, Hashable, Sendable {
    let key: String
    let value: String
}

/// One local project task, stored as flat `key: value` frontmatter + Markdown body.
struct PCodeTask: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    var title: String
    var body: String
    var ready: Bool
    var done: Bool
    var createdAt: String
    var updatedAt: String
    var blockedBy: [String]
    var discoveredFrom: String
    var sessionID: String
    var extra: [PCodeTaskExtraField]

    init(
        id: String,
        title: String,
        body: String = "",
        ready: Bool = false,
        done: Bool = false,
        createdAt: String = "",
        updatedAt: String = "",
        blockedBy: [String] = [],
        discoveredFrom: String = "",
        sessionID: String = "",
        extra: [PCodeTaskExtraField] = []
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.ready = ready
        self.done = done
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.blockedBy = blockedBy
        self.discoveredFrom = discoveredFrom
        self.sessionID = sessionID
        self.extra = extra
    }

    /// The prompt sent when starting or taking this task.
    var promptText: String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty && !cleanBody.isEmpty {
            return "\(cleanTitle)\n\n\(cleanBody)"
        }
        return cleanBody.isEmpty ? cleanTitle : cleanBody
    }

    /// The model to start this task's session with (`model:` frontmatter); empty for the default.
    /// Stored as an extra field, matching `Task.model` in `src/pcode/tasks.py`.
    var model: String {
        get { extraValue("model") }
        set { setExtraValue("model", newValue) }
    }

    static let efforts: Set<String> = ["low", "medium", "high", "xhigh", "default"]

    /// The thinking effort to start this task's session with (`effort:` frontmatter); empty
    /// for the model's saved effort. Matches `Task.effort` in `src/pcode/tasks.py`, which
    /// applies it to that session only.
    var effort: String {
        get {
            let value = extraValue("effort").lowercased()
            return Self.efforts.contains(value) ? value : ""
        }
        set { setExtraValue("effort", Self.efforts.contains(newValue) ? newValue : "") }
    }

    /// The session's last done verdict (`done`, `blocked`, `waiting`, `stuck`), written by
    /// `report_status` in `src/pcode/extensions/done.py`; empty when none stands.
    var verdict: String { extraValue("verdict") }
    /// Done and every check of the definition of done passed, rather than only claimed.
    var verdictVerified: Bool { extraValue("verdict_verified") == "true" }
    /// The verdict's one-line reason, and for `blocked` what the model needs from you.
    var verdictReason: String { extraValue("verdict_reason") }
    var verdictNeeds: String { extraValue("verdict_needs") }
    /// Hidden with its archived session (`archived: true`); restoring the session restores it.
    var archived: Bool { extraValue("archived") == "true" }
    /// Filed by the done extension for a session's unfinished turn, not written by you.
    var isAuto: Bool { extraValue("auto") == "true" }

    /// Why the bound session's last working turn isn't done (`Task.unfinished` in
    /// `src/pcode/tasks.py`): blocked, stuck, waiting, unreported, failed, interrupted.
    var unfinishedVerdict: String {
        let value = verdict
        guard !done, !sessionID.isEmpty, !value.isEmpty, value != "done" else { return "" }
        return value
    }

    /// Dropped to Backlog by hand: unbound from its session, which then files no new
    /// card for it (`unbound_from`, read by `src/pcode/extensions/done.py`).
    mutating func unbindToBacklog() {
        let from = sessionID
        for key in ["verdict", "verdict_verified", "verdict_reason", "verdict_needs", "verdict_at", "auto"] {
            setExtraValue(key, "")
        }
        if !from.isEmpty { setExtraValue("unbound_from", from) }
        sessionID = ""
        ready = false
        done = false
    }

    private func extraValue(_ key: String) -> String {
        extra.first { $0.key == key }?.value.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private mutating func setExtraValue(_ key: String, _ value: String) {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let index = extra.firstIndex { $0.key == key }
        // Drop hand-edited duplicates too, so both readers agree on one value.
        extra.removeAll { $0.key == key }
        if !clean.isEmpty {
            extra.insert(PCodeTaskExtraField(key: key, value: clean), at: min(index ?? extra.count, extra.count))
        }
    }

    /// First non-empty line of the body for compact card previews.
    var bodyPreview: String? {
        for raw in body.components(separatedBy: .newlines) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }
}

/// The six board columns: two manual (Backlog, Ready) and four derived from session state.
enum PCodeTaskColumn: String, CaseIterable, Identifiable, Equatable, Sendable {
    case backlog
    case ready
    case running
    /// Work you asked for whose last working turn ended without a done.
    case unfinished
    case needsYou
    case done

    var id: String { rawValue }

    var title: String {
        switch self {
        case .backlog: return "Backlog"
        case .ready: return "Ready"
        case .running: return "Running"
        case .unfinished: return "Unfinished"
        case .needsYou: return "Inbox"
        case .done: return "Done"
        }
    }

    var isManual: Bool {
        self == .backlog || self == .ready
    }
}

/// Why a card is sitting in the Inbox or Unfinished column.
enum PCodeNeedsYouReason: Equatable, Hashable, Sendable {
    case waiting
    case failed(String?)
    case unread
    case review
    /// Unfinished: the model's verdict (needs you, cannot progress, waits on CI or a
    /// deploy), or the harness's when a turn changed things and filed none or broke off.
    case blocked
    case stuck
    case pending
    /// Pending, but its session is closed, so nothing is re-checking it.
    case stale
    case unreported
    case interrupted

    var label: String {
        switch self {
        case .waiting: return "Waiting"
        case .failed: return "Failed"
        case .unread: return "Unread"
        case .review: return "Review"
        case .blocked: return "Blocked"
        case .stuck: return "Stuck"
        case .pending: return "Pending"
        case .stale: return "Pending · stale"
        case .unreported: return "Unreported"
        case .interrupted: return "Interrupted"
        }
    }

    /// Higher-urgency reasons sort to the top of the column.
    var sortPriority: Int {
        switch self {
        case .waiting: return 0
        case .blocked: return 1
        case .failed: return 2
        case .stuck: return 3
        case .interrupted: return 4
        case .unreported: return 5
        case .unread: return 6
        case .review: return 7
        case .stale: return 8
        case .pending: return 9
        }
    }
}

enum PCodeTaskStoreError: Error, LocalizedError, Equatable {
    case invalidFormat(String)
    case invalidID(String)
    case emptyTitle
    case notFound(String)
    case ioFailure(String)

    var errorDescription: String? {
        switch self {
        case .invalidFormat(let detail): return detail
        case .invalidID(let id): return "Invalid task ID: \(id)"
        case .emptyTitle: return "Task title must not be empty."
        case .notFound(let id): return "Task \(id) not found."
        case .ioFailure(let detail): return detail
        }
    }
}

/// Pure parser, formatter, path resolver, and direct-to-disk CRUD for local pcode tasks.
///
/// Matches `src/pcode/tasks.py` byte-for-byte, verified against shared fixtures in
/// `tests/data/task_cases.json`. Works with zero pcode processes running.
enum PCodeTaskStore {
    private static let knownKeys: Set<String> = [
        "id",
        "title",
        "ready",
        "done",
        "created_at",
        "updated_at",
        "blocked_by",
        "discovered_from",
        "session_id",
    ]

    static func tasksRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let dir = environment["PCODE_TASK_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        }
        let state = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        return URL(fileURLWithPath: state).appendingPathComponent("pcode/tasks")
    }

    static func normalizeProjectPath(_ path: String) -> String {
        if path.count > 1 {
            var trimmed = path
            while trimmed.count > 1 && trimmed.hasSuffix("/") {
                trimmed.removeLast()
            }
            return trimmed
        }
        return path
    }

    /// POSIX `realpath`, matching Python's `Path.resolve()` (unlike `URL.resolvingSymlinksInPath()`,
    /// which strips `/private` from `/tmp`, `/var`, and `/etc` on macOS).
    static func realpathString(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if let resolved = Darwin.realpath(expanded, nil) {
            defer { free(resolved) }
            return normalizeProjectPath(String(cString: resolved))
        }
        let fallback = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL.path
        return normalizeProjectPath(fallback)
    }

    /// Resolve symlinks and linked git worktrees to the repository's main checkout,
    /// mirroring Python's `worktree.repo_scope` (`_read_main_checkout`) without spawning `git`.
    static func resolveMainCheckout(for path: String) -> String {
        let resolved = realpathString(path)

        let fm = FileManager.default
        var current = URL(fileURLWithPath: resolved)
        while true {
            let dotGit = current.appendingPathComponent(".git")
            var st = stat()
            if lstat(dotGit.path, &st) == 0 {
                let mode = st.st_mode & S_IFMT
                if mode == S_IFDIR {
                    return realpathString(current.path)
                }
                if mode == S_IFREG || mode == S_IFLNK {
                    let dirResolved = realpathString(current.path)
                    let dotGitReal = realpathString(dotGit.path)
                    // Reject escaping symlink `.git` pointing outside this checkout.
                    if mode == S_IFLNK && !(dotGitReal == dirResolved || dotGitReal.hasPrefix(dirResolved + "/")) {
                        return resolved
                    }
                    if let content = try? String(contentsOf: dotGit, encoding: .utf8) {
                        let line = content.trimmingCharacters(in: .whitespacesAndNewlines)
                        if line.hasPrefix("gitdir:") {
                            let rawGitDir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                            let gitDirRawPath = rawGitDir.hasPrefix("/")
                                ? rawGitDir
                                : current.appendingPathComponent(rawGitDir).path
                            let gitDirPath = realpathString(gitDirRawPath)
                            let gitDirURL = URL(fileURLWithPath: gitDirPath)
                            let commonFile = gitDirURL.appendingPathComponent("commondir")
                            if let rawCommon = try? String(contentsOf: commonFile, encoding: .utf8) {
                                let trimmedCommon = rawCommon.trimmingCharacters(in: .whitespacesAndNewlines)
                                let commonRawPath = trimmedCommon.hasPrefix("/")
                                    ? trimmedCommon
                                    : gitDirURL.appendingPathComponent(trimmedCommon).path
                                let commonPath = realpathString(commonRawPath)
                                let commonURL = URL(fileURLWithPath: commonPath)
                                let worktreesPath = realpathString(commonURL.appendingPathComponent("worktrees").path)
                                let backrefFile = gitDirURL.appendingPathComponent("gitdir")
                                // Require bidirectional worktree registration so an untrusted repo
                                // cannot spoof a `.git` file pointing at another repository.
                                if commonURL.lastPathComponent == ".git",
                                   gitDirURL.deletingLastPathComponent().path == worktreesPath,
                                   let rawBackref = try? String(contentsOf: backrefFile, encoding: .utf8)
                                {
                                    let trimmedBackref = rawBackref.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !trimmedBackref.isEmpty {
                                        let backrefRaw = trimmedBackref.hasPrefix("/")
                                            ? trimmedBackref
                                            : gitDirURL.appendingPathComponent(trimmedBackref).path
                                        if realpathString(backrefRaw) == dotGitReal {
                                            return realpathString(commonURL.deletingLastPathComponent().path)
                                        }
                                    }
                                }
                            } else {
                                // Submodule `.git` file without `commondir`: root is the submodule checkout.
                                return dirResolved
                            }
                        }
                    }
                }
                break
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return resolved
    }

    /// Deterministic directory key for a canonical project path.
    /// Identical to `pcode.tasks.project_key`.
    static func projectKey(for projectPath: String) -> String {
        let normalized = normalizeProjectPath(projectPath)
        let base: String
        if normalized == "/" {
            base = "root"
        } else if let idx = normalized.lastIndex(of: "/") {
            base = String(normalized[normalized.index(after: idx)...])
        } else {
            base = normalized
        }

        var slugChars: [Character] = []
        var lastDash = false
        for scalar in base.lowercased().unicodeScalars {
            let v = scalar.value
            if (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) || v == 0x2D || v == 0x5F {
                slugChars.append(Character(scalar))
                lastDash = false
            } else if !lastDash {
                slugChars.append("-")
                lastDash = true
            }
        }
        var slug = String(slugChars)
        while slug.hasPrefix("-") { slug.removeFirst() }
        while slug.hasSuffix("-") { slug.removeLast() }
        if slug.count > 32 {
            slug = String(slug.prefix(32))
            while slug.hasSuffix("-") { slug.removeLast() }
        }
        if slug.isEmpty { slug = "project" }

        let digest = SHA256.hash(data: Data(normalized.utf8))
            .prefix(6)
            .map { String(format: "%02x", $0) }
            .joined()
        return "\(slug)-\(digest)"
    }

    static func projectDirectory(
        for projectPath: String,
        root: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let resolved = resolveMainCheckout(for: projectPath)
        let baseRoot = root ?? tasksRoot(environment: environment)
        return baseRoot.appendingPathComponent(projectKey(for: resolved))
    }

    // MARK: - Parsing & Formatting

    static func isValidTaskID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        let scalars = Array(id.unicodeScalars)
        guard let first = scalars.first else { return false }
        let isAlphaNum: (UnicodeScalar) -> Bool = { s in
            (s.value >= 0x61 && s.value <= 0x7A) || (s.value >= 0x30 && s.value <= 0x39)
        }
        guard isAlphaNum(first) else { return false }
        for s in scalars {
            if !(isAlphaNum(s) || s.value == 0x2D || s.value == 0x5F) {
                return false
            }
        }
        return true
    }

    private static func isValidKey(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        for s in key.unicodeScalars {
            let v = s.value
            if !((v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) || v == 0x5F) {
                return false
            }
        }
        return true
    }

    private static func cleanSingleLine(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseIDList(_ raw: String, strict: Bool = false) throws -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for part in raw.split(separator: ",", omittingEmptySubsequences: false) {
            let cleaned = cleanSingleLine(String(part))
            if cleaned.isEmpty { continue }
            if strict && !isValidTaskID(cleaned) {
                throw PCodeTaskStoreError.invalidID(cleaned)
            }
            if seen.insert(cleaned).inserted {
                result.append(cleaned)
            }
        }
        return result
    }

    static func parse(_ text: String, fallbackID: String = "") throws -> PCodeTask {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = lines.first, first == "---" else {
            throw PCodeTaskStoreError.invalidFormat("Task file must start with '---' frontmatter delimiter.")
        }
        var closingIndex: Int?
        for idx in 1..<lines.count where lines[idx] == "---" {
            closingIndex = idx
            break
        }
        guard let closing = closingIndex else {
            throw PCodeTaskStoreError.invalidFormat("Task file frontmatter is missing closing '---' delimiter.")
        }

        var fields: [String: String] = [:]
        var extra: [PCodeTaskExtraField] = []
        for rawLine in lines[1..<closing] {
            let stripped = rawLine.trimmingCharacters(in: .whitespaces)
            if stripped.isEmpty || stripped.hasPrefix("#") { continue }
            guard let colon = rawLine.firstIndex(of: ":") else {
                throw PCodeTaskStoreError.invalidFormat("Invalid frontmatter line (missing ':'): \(rawLine)")
            }
            let key = rawLine[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard isValidKey(key) else {
                throw PCodeTaskStoreError.invalidFormat("Invalid frontmatter key: \(key)")
            }
            let value = rawLine[rawLine.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if knownKeys.contains(key) {
                fields[key] = value
            } else {
                extra.append(PCodeTaskExtraField(key: key, value: value))
            }
        }

        var rest = Array(lines[(closing + 1)...])
        if rest.last == "" {
            rest.removeLast()
        }
        if rest.first == "" {
            rest.removeFirst()
        }
        let body = rest.joined(separator: "\n")

        let idCandidate = (fields["id"] ?? "").trimmingCharacters(in: .whitespaces)
        let taskID = idCandidate.isEmpty ? fallbackID.trimmingCharacters(in: .whitespaces) : idCandidate
        guard isValidTaskID(taskID) else {
            throw PCodeTaskStoreError.invalidID(taskID)
        }
        let title = (fields["title"] ?? "").trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else {
            throw PCodeTaskStoreError.emptyTitle
        }

        return PCodeTask(
            id: taskID,
            title: title,
            body: body,
            ready: (fields["ready"] ?? "false").trimmingCharacters(in: .whitespaces).lowercased() == "true",
            done: (fields["done"] ?? "false").trimmingCharacters(in: .whitespaces).lowercased() == "true",
            createdAt: (fields["created_at"] ?? "").trimmingCharacters(in: .whitespaces),
            updatedAt: (fields["updated_at"] ?? "").trimmingCharacters(in: .whitespaces),
            blockedBy: (try? parseIDList(fields["blocked_by"] ?? "")) ?? [],
            discoveredFrom: (fields["discovered_from"] ?? "").trimmingCharacters(in: .whitespaces),
            sessionID: (fields["session_id"] ?? "").trimmingCharacters(in: .whitespaces),
            extra: extra
        )
    }

    static func format(_ task: PCodeTask) throws -> String {
        guard isValidTaskID(task.id) else {
            throw PCodeTaskStoreError.invalidID(task.id)
        }
        let title = cleanSingleLine(task.title)
        guard !title.isEmpty else {
            throw PCodeTaskStoreError.emptyTitle
        }

        var lines: [String] = [
            "---",
            "id: \(task.id)",
            "title: \(title)",
            "ready: \(task.ready ? "true" : "false")",
            "done: \(task.done ? "true" : "false")",
        ]
        let created = cleanSingleLine(task.createdAt)
        if !created.isEmpty { lines.append("created_at: \(created)") }
        let updated = cleanSingleLine(task.updatedAt)
        if !updated.isEmpty { lines.append("updated_at: \(updated)") }
        let blocked = try parseIDList(task.blockedBy.joined(separator: ","), strict: true)
        if !blocked.isEmpty { lines.append("blocked_by: \(blocked.joined(separator: ", "))") }
        let discovered = cleanSingleLine(task.discoveredFrom)
        if !discovered.isEmpty { lines.append("discovered_from: \(discovered)") }
        let session = cleanSingleLine(task.sessionID)
        if !session.isEmpty { lines.append("session_id: \(session)") }
        for field in task.extra {
            let key = field.key.trimmingCharacters(in: .whitespaces).lowercased()
            if knownKeys.contains(key) || !isValidKey(key) { continue }
            lines.append("\(key): \(cleanSingleLine(field.value))")
        }
        lines.append("---")

        let body = task.body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if !body.isEmpty {
            return lines.joined(separator: "\n") + "\n\n" + body + "\n"
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Disk CRUD

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func utcNow() -> String {
        isoFormatter.string(from: Date())
    }

    static func parseDate(_ iso: String) -> Date? {
        guard !iso.isEmpty else { return nil }
        return isoFormatter.date(from: iso)
    }

    static func newTaskID(existing: Set<String> = []) -> String {
        for _ in 0..<16 {
            let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
            if !existing.contains(id) { return id }
        }
        return String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
    }

    private static func atomicWrite(_ text: String, to target: URL) throws {
        let dir = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tmp")
        let data = Data(text.utf8)
        let fd = open(tmp.path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
        guard fd >= 0 else {
            throw PCodeTaskStoreError.ioFailure("Could not open temp file for \(target.lastPathComponent).")
        }
        let ok: Bool = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written <= 0 { return false }
                offset += written
                remaining -= written
            }
            return true
        }
        close(fd)
        guard ok else {
            try? FileManager.default.removeItem(at: tmp)
            throw PCodeTaskStoreError.ioFailure("Failed writing \(target.lastPathComponent).")
        }
        if rename(tmp.path, target.path) != 0 {
            try? FileManager.default.removeItem(at: tmp)
            throw PCodeTaskStoreError.ioFailure("Failed renaming \(target.lastPathComponent).")
        }
    }

    private static func writeProjectMarker(projectPath: String, in directory: URL) {
        let marker = directory.appendingPathComponent(".project")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        let resolved = resolveMainCheckout(for: projectPath)
        try? atomicWrite(resolved + "\n", to: marker)
    }

    static func list(
        projectPath: String,
        includeDone: Bool = true,
        root: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [PCodeTask] {
        let dir = projectDirectory(for: projectPath, root: root, environment: environment)
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        var tasks: [PCodeTask] = []
        var seenIDs = Set<String>()
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = url.lastPathComponent
            if name.hasPrefix(".") || url.pathExtension != "md" { continue }
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            let stem = url.deletingPathExtension().lastPathComponent
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  let task = try? parse(text, fallbackID: stem)
            else { continue }
            // Deduplicate if two files declare the same ID on disk (e.g., manual copy).
            guard seenIDs.insert(task.id).inserted else { continue }
            if includeDone || !task.done {
                tasks.append(task)
            }
        }
        return tasks.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id > rhs.id
        }
    }

    static func get(
        id: String,
        projectPath: String,
        root: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> PCodeTask? {
        let lower = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        let dir = projectDirectory(for: projectPath, root: root, environment: environment)
        if isValidTaskID(lower) {
            let file = dir.appendingPathComponent("\(lower).md")
            var st = stat()
            if lstat(file.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
               let text = try? String(contentsOf: file, encoding: .utf8),
               let task = try? parse(text, fallbackID: lower)
            {
                return task
            }
        }
        let matches = list(projectPath: projectPath, includeDone: true, root: root, environment: environment)
            .filter { $0.id.hasPrefix(lower) }
        return matches.count == 1 ? matches[0] : nil
    }

    /// True if a live process currently holds a start claim on `id`.
    static func isClaimed(
        id: String,
        projectPath: String,
        root: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let lower = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidTaskID(lower) else { return false }
        let claim = projectDirectory(for: projectPath, root: root, environment: environment)
            .appendingPathComponent(".claims/\(lower).json")
        var st = stat()
        guard lstat(claim.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        guard let data = try? Data(contentsOf: claim),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid = obj["pid"] as? Int32, pid > 0
        else {
            // Treat a fresh unreadable/empty claim as active until stale (60s).
            let age = Date().timeIntervalSince1970 - TimeInterval(st.st_mtimespec.tv_sec)
            return age < 60
        }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    @discardableResult
    static func create(
        projectPath: String,
        title: String,
        body: String = "",
        ready: Bool = false,
        blockedBy: [String] = [],
        discoveredFrom: String = "",
        sessionID: String = "",
        model: String = "",
        root: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> PCodeTask {
        let cleanTitle = cleanSingleLine(title)
        guard !cleanTitle.isEmpty else { throw PCodeTaskStoreError.emptyTitle }
        let existing = Set(list(projectPath: projectPath, includeDone: true, root: root, environment: environment).map(\.id))
        let now = utcNow()
        let normalizedBody = body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
        var task = PCodeTask(
            id: newTaskID(existing: existing),
            title: cleanTitle,
            body: normalizedBody,
            ready: ready,
            done: false,
            createdAt: now,
            updatedAt: now,
            blockedBy: try parseIDList(blockedBy.joined(separator: ","), strict: true),
            discoveredFrom: cleanSingleLine(discoveredFrom),
            sessionID: cleanSingleLine(sessionID)
        )
        task.model = cleanSingleLine(model)
        let dir = projectDirectory(for: projectPath, root: root, environment: environment)
        let content = try format(task)
        try atomicWrite(content, to: dir.appendingPathComponent("\(task.id).md"))
        writeProjectMarker(projectPath: projectPath, in: dir)
        return task
    }

    @discardableResult
    static func save(
        _ task: PCodeTask,
        projectPath: String,
        root: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> PCodeTask {
        var updated = task
        updated.updatedAt = utcNow()
        let dir = projectDirectory(for: projectPath, root: root, environment: environment)
        let content = try format(updated)
        try atomicWrite(content, to: dir.appendingPathComponent("\(updated.id).md"))
        writeProjectMarker(projectPath: projectPath, in: dir)
        return updated
    }

    @discardableResult
    static func setReady(
        _ ready: Bool,
        id: String,
        projectPath: String,
        root: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> PCodeTask {
        guard var task = get(id: id, projectPath: projectPath, root: root, environment: environment) else {
            throw PCodeTaskStoreError.notFound(id)
        }
        task.ready = ready
        task.done = false
        return try save(task, projectPath: projectPath, root: root, environment: environment)
    }

    @discardableResult
    static func setDone(
        _ done: Bool,
        id: String,
        projectPath: String,
        root: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> PCodeTask {
        guard var task = get(id: id, projectPath: projectPath, root: root, environment: environment) else {
            throw PCodeTaskStoreError.notFound(id)
        }
        task.done = done
        return try save(task, projectPath: projectPath, root: root, environment: environment)
    }

    @discardableResult
    static func bindSession(
        _ sessionID: String,
        id: String,
        projectPath: String,
        root: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> PCodeTask {
        guard var task = get(id: id, projectPath: projectPath, root: root, environment: environment) else {
            throw PCodeTaskStoreError.notFound(id)
        }
        task.sessionID = cleanSingleLine(sessionID)
        let saved = try save(task, projectPath: projectPath, root: root, environment: environment)
        let claim = projectDirectory(for: projectPath, root: root, environment: environment)
            .appendingPathComponent(".claims/\(saved.id).json")
        try? FileManager.default.removeItem(at: claim)
        return saved
    }

    static func delete(
        id: String,
        projectPath: String,
        root: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard isValidTaskID(id) else { return }
        let dir = projectDirectory(for: projectPath, root: root, environment: environment)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(id).md"))
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(".claims/\(id).json"))
    }
}

// MARK: - Directory Watcher

/// Watches each project's local task directory off the main thread so Backlog, Ready,
/// and board views update immediately when the CLI, an agent, or the app writes a card.
final class PCodeTaskWatcher: ObservableObject {
    @Published private(set) var tasksByProject: [String: [PCodeTask]] = [:]

    private static let coalesce: DispatchTimeInterval = .milliseconds(40)
    private static let pollInterval: TimeInterval = 5

    private let root: URL?
    private let queue = DispatchQueue(label: "pcode.task.watcher", qos: .utility)
    private var watchedProjects: [String] = []
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var pendingProjects = Set<String>()
    private var pollTimer: DispatchSourceTimer?

    init(root: URL? = nil) {
        self.root = root
        queue.async { [weak self] in self?.startTimer() }
    }

    deinit {
        pollTimer?.cancel()
        for source in sources.values {
            source.cancel()
        }
    }

    func setProjects(_ projectPaths: [String]) {
        let normalized = Array(Set(projectPaths.map { PCodeWorkspace.normalizePath($0) })).sorted()
        queue.async { [weak self] in
            guard let self, self.watchedProjects != normalized else { return }
            let nextSet = Set(normalized)
            for (path, source) in self.sources where !nextSet.contains(path) {
                source.cancel()
                self.sources.removeValue(forKey: path)
            }
            self.watchedProjects = normalized
            for path in normalized {
                self.openSourceIfNeeded(for: path)
            }
            self.scanAll()
        }
    }

    func ensureWatched(_ projectPath: String) {
        let normalized = PCodeWorkspace.normalizePath(projectPath)
        guard !normalized.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            if !self.watchedProjects.contains(normalized) {
                self.watchedProjects = (self.watchedProjects + [normalized]).sorted()
            }
            self.openSourceIfNeeded(for: normalized)
            let list = PCodeTaskStore.list(projectPath: normalized, includeDone: true, root: self.root)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.tasksByProject[normalized] != list {
                    self.tasksByProject[normalized] = list
                }
            }
        }
    }

    func reload(projectPath: String) {
        ensureWatched(projectPath)
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.pollInterval, repeating: Self.pollInterval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            for path in self.watchedProjects where self.sources[path] == nil {
                self.openSourceIfNeeded(for: path)
            }
            self.scanAll()
        }
        timer.resume()
        pollTimer = timer
    }

    private func openSourceIfNeeded(for projectPath: String) {
        guard sources[projectPath] == nil else { return }
        let dir = PCodeTaskStore.projectDirectory(for: projectPath, root: root)
        let fd = Darwin.open(dir.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: queue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            if let flags = source?.data, !flags.isDisjoint(with: [.delete, .rename]) {
                source?.cancel()
                self.sources.removeValue(forKey: projectPath)
            }
            self.scheduleScan(for: projectPath)
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        sources[projectPath] = source
    }

    private func scheduleScan(for projectPath: String) {
        guard pendingProjects.insert(projectPath).inserted else { return }
        queue.asyncAfter(deadline: .now() + Self.coalesce) { [weak self] in
            guard let self else { return }
            self.pendingProjects.remove(projectPath)
            let list = PCodeTaskStore.list(projectPath: projectPath, includeDone: true, root: self.root)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.tasksByProject[projectPath] != list {
                    self.tasksByProject[projectPath] = list
                }
            }
        }
    }

    private func scanAll() {
        var next: [String: [PCodeTask]] = [:]
        for path in watchedProjects {
            next[path] = PCodeTaskStore.list(projectPath: path, includeDone: true, root: root)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.tasksByProject != next else { return }
            self.tasksByProject = next
        }
    }
}

// MARK: - Board Projection (Pure Derivation)

/// Lightweight, testable snapshot of a session's live state for board column derivation.
struct PCodeBoardSessionSnapshot: Equatable, Sendable {
    let sessionID: String
    let paneID: UUID?
    let title: String
    let activity: PCodeSessionPane.Activity
    let failureReason: String?
    let isUnread: Bool
    let isOpenPane: Bool
    let isHosted: Bool
    let worktreeName: String?
    let planCompleted: Int
    let planTotal: Int
    let planHeadline: String?
    let updatedDate: Date?

    var planLabel: String? {
        guard planTotal > 0 else { return nil }
        return "\(planCompleted)/\(planTotal)"
    }
}

/// One rendered card on the Kanban board (backed by a task, a live session, or both).
struct PCodeBoardCard: Identifiable, Equatable, Sendable {
    let id: String
    let task: PCodeTask?
    let session: PCodeBoardSessionSnapshot?
    let column: PCodeTaskColumn
    let title: String
    let bodyPreview: String?
    let blockerIDs: [String]
    let blockerTitles: [String]
    let needsYouReason: PCodeNeedsYouReason?
    let worktreeName: String?
    let planLabel: String?
    let planHeadline: String?
    let updatedDate: Date?

    var isBlocked: Bool { !blockerIDs.isEmpty }
    var sessionID: String? {
        if let s = session?.sessionID, !s.isEmpty { return s }
        if let t = task?.sessionID, !t.isEmpty { return t }
        return nil
    }
    var canMerge: Bool {
        (column == .needsYou || column == .unfinished) && worktreeName != nil && sessionID != nil
    }
}

/// Pure rules turning a project's task files + live session snapshots into the five columns.
enum PCodeTaskBoard {
    static func activeBlockers(for task: PCodeTask, in tasksByID: [String: PCodeTask]) -> [PCodeTask] {
        task.blockedBy.compactMap { blockerID in
            guard let blocker = tasksByID[blockerID], !blocker.done else { return nil }
            return blocker
        }
    }

    static func needsYouReason(for session: PCodeBoardSessionSnapshot?) -> PCodeNeedsYouReason {
        guard let session else { return .review }
        switch session.activity {
        case .waiting:
            return .waiting
        case .failed:
            return .failed(session.failureReason)
        case .idle, .running:
            return session.isUnread ? .unread : .review
        }
    }

    /// Why a task sits in Unfinished, from its verdict; nil when it doesn't belong there.
    static func unfinishedReason(
        for task: PCodeTask,
        session: PCodeBoardSessionSnapshot?
    ) -> PCodeNeedsYouReason? {
        switch task.unfinishedVerdict {
        case "": return nil
        case "blocked": return .blocked
        case "stuck": return .stuck
        case "unreported": return .unreported
        case "interrupted": return .interrupted
        case "failed": return .failed(task.verdictReason.isEmpty ? nil : task.verdictReason)
        case "waiting":
            // Re-checks run in the session's process: with it closed, nothing settles this.
            let live = session.map { $0.isOpenPane || $0.isHosted } ?? false
            return live ? .pending : .stale
        default: return .unreported
        }
    }

    static func buildColumns(
        tasks: [PCodeTask],
        sessions: [PCodeBoardSessionSnapshot],
        startingTaskIDs: Set<String> = []
    ) -> [PCodeTaskColumn: [PCodeBoardCard]] {
        var columns: [PCodeTaskColumn: [PCodeBoardCard]] = Dictionary(
            uniqueKeysWithValues: PCodeTaskColumn.allCases.map { ($0, []) }
        )
        let tasksByID = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sessionsByID = Dictionary(sessions.map { ($0.sessionID, $0) }, uniquingKeysWith: { first, _ in first })
        var claimedSessions = Set<String>()

        for task in tasks {
            if task.archived {
                // Hidden with its session; still claim the session so it gets no ad-hoc card.
                if !task.sessionID.isEmpty { claimedSessions.insert(task.sessionID) }
                continue
            }
            let blockers = activeBlockers(for: task, in: tasksByID)
            let linkedSession = task.sessionID.isEmpty ? nil : sessionsByID[task.sessionID]
            if !task.sessionID.isEmpty {
                claimedSessions.insert(task.sessionID)
            }

            let column: PCodeTaskColumn
            let reason: PCodeNeedsYouReason?
            if task.done {
                column = .done
                reason = nil
            } else if !task.sessionID.isEmpty {
                if linkedSession?.activity == .running {
                    column = .running
                    reason = nil
                } else if linkedSession?.activity != .waiting,
                          linkedSession?.activity != .failed
                            || ["failed", "interrupted"].contains(task.unfinishedVerdict),
                          let unfinished = unfinishedReason(for: task, session: linkedSession) {
                    // A session waiting on your input stays in Inbox: that is the next step.
                    // So does one whose latest turn failed over an older verdict, which no
                    // longer describes it; a failure pcode filed itself belongs here.
                    column = .unfinished
                    reason = unfinished
                } else {
                    column = .needsYou
                    reason = needsYouReason(for: linkedSession)
                }
            } else if startingTaskIDs.contains(task.id) {
                column = .running
                reason = nil
            } else if task.ready {
                column = .ready
                reason = nil
            } else {
                column = .backlog
                reason = nil
            }

            let updated = linkedSession?.updatedDate
                ?? PCodeTaskStore.parseDate(task.updatedAt)
                ?? PCodeTaskStore.parseDate(task.createdAt)
            let card = PCodeBoardCard(
                id: "task:\(task.id)",
                task: task,
                session: linkedSession,
                column: column,
                title: task.title,
                bodyPreview: task.bodyPreview,
                blockerIDs: blockers.map(\.id),
                blockerTitles: blockers.map(\.title),
                needsYouReason: reason,
                worktreeName: linkedSession?.worktreeName,
                planLabel: linkedSession?.planLabel,
                planHeadline: linkedSession?.planHeadline,
                updatedDate: updated
            )
            columns[column, default: []].append(card)
        }

        // Active sessions not started from a task card still appear in Running / Inbox,
        // keeping the board a true second view of the sessions you already have.
        for session in sessions where !claimedSessions.contains(session.sessionID) {
            if session.activity == .running {
                let card = PCodeBoardCard(
                    id: "session:\(session.sessionID)",
                    task: nil,
                    session: session,
                    column: .running,
                    title: session.title,
                    bodyPreview: nil,
                    blockerIDs: [],
                    blockerTitles: [],
                    needsYouReason: nil,
                    worktreeName: session.worktreeName,
                    planLabel: session.planLabel,
                    planHeadline: session.planHeadline,
                    updatedDate: session.updatedDate
                )
                columns[.running, default: []].append(card)
            } else if session.isOpenPane || session.isHosted || session.isUnread || session.activity == .waiting || session.activity == .failed {
                let card = PCodeBoardCard(
                    id: "session:\(session.sessionID)",
                    task: nil,
                    session: session,
                    column: .needsYou,
                    title: session.title,
                    bodyPreview: nil,
                    blockerIDs: [],
                    blockerTitles: [],
                    needsYouReason: needsYouReason(for: session),
                    worktreeName: session.worktreeName,
                    planLabel: session.planLabel,
                    planHeadline: session.planHeadline,
                    updatedDate: session.updatedDate
                )
                columns[.needsYou, default: []].append(card)
            }
        }

        // Sort each column predictably.
        columns[.ready]?.sort { lhs, rhs in
            if lhs.isBlocked != rhs.isBlocked { return !lhs.isBlocked }
            return (lhs.updatedDate ?? .distantPast) > (rhs.updatedDate ?? .distantPast)
        }
        columns[.backlog]?.sort { ($0.updatedDate ?? .distantPast) > ($1.updatedDate ?? .distantPast) }
        columns[.running]?.sort { ($0.updatedDate ?? .distantPast) > ($1.updatedDate ?? .distantPast) }
        // Most urgent first; in Unfinished, cards still moving on their own (Pending) go last.
        for column in [PCodeTaskColumn.needsYou, .unfinished] {
            columns[column]?.sort { lhs, rhs in
                let lp = lhs.needsYouReason?.sortPriority ?? 99
                let rp = rhs.needsYouReason?.sortPriority ?? 99
                if lp != rp { return lp < rp }
                return (lhs.updatedDate ?? .distantPast) > (rhs.updatedDate ?? .distantPast)
            }
        }
        columns[.done]?.sort { ($0.updatedDate ?? .distantPast) > ($1.updatedDate ?? .distantPast) }

        return columns
    }
}
