import AppKit
import Foundation

// Saved Browser assistant conversations: what the user saw (questions, answers, step
// summaries) and the pages involved, as title + credential-free URL. Never saved: grants,
// approvals, tab ids, cookies, screenshots, page snapshots, or text selected in a tab whose
// profile keeps agents out (such text is never captured in the first place). Resuming a
// conversation sends its text back to the model (`load`, protocol 2); a page is shared
// again only by the normal Send flow.

/// A page a conversation shared: a title and a credential-free http(s) URL.
struct PCodeBrowserAssistantPage: Codable, Hashable, Sendable {
    var title: String
    var url: String

    var host: String { URL(string: url)?.host ?? "" }

    static let maxTitleCharacters = 200

    /// `raw` as agents see it (`agentFacingURL`: no fragment, credentials or token-like
    /// query parameters), or nil for anything but http(s).
    static func make(title: String, url raw: String) -> PCodeBrowserAssistantPage? {
        let cleaned = PCodeInspectorBrowserStore.agentFacingURL(raw)
        guard let parsed = URL(string: cleaned), ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""),
              let host = parsed.host, !host.isEmpty
        else { return nil }
        let trimmed = title.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return PCodeBrowserAssistantPage(
            title: trimmed.isEmpty ? host : String(trimmed.prefix(maxTitleCharacters)), url: cleaned)
    }
}

/// One saved conversation, `<id>.json` in the store's directory.
struct PCodeBrowserAssistantRecord: Codable, Identifiable, Equatable, Sendable {
    static let currentVersion = 1
    static let maxPages = 50
    static let maxStepsPerTurn = 60
    static let maxAnswerCharacters = 40_000
    static let maxStepSummaryCharacters = 300
    /// Encoded size cap; the oldest turns go first.
    static let maxBytes = 1_000_000

    struct Step: Codable, Equatable, Sendable {
        var name: String
        var summary: String?
        var ok: Bool?
    }

    enum TurnState: String, Codable, Sendable {
        case done, cancelled, failed
        /// Still running when last saved (the app quit or crashed mid-request).
        case interrupted
    }

    struct Turn: Codable, Equatable, Sendable {
        var prompt: String
        /// Page text the user asked about; only ever from tabs agents may use.
        var selection: String?
        var answer: String
        var steps: [Step]
        var state: TurnState
        var error: String?
        var startedAt: Date
        var pages: [PCodeBrowserAssistantPage]
    }

    var version = currentVersion
    let id: UUID
    var title: String
    let createdAt: Date
    var updatedAt: Date
    /// The model the conversation ran on, for the provider check when it resumes.
    var model: String?
    var turns: [Turn]

    /// Every page the turns reference, first mention first.
    var pages: [PCodeBrowserAssistantPage] {
        var seen = Set<String>()
        return Array(turns.flatMap(\.pages).filter { seen.insert($0.url).inserted }.prefix(Self.maxPages))
    }

    /// Distinct hosts of `pages`, in order.
    var hosts: [String] {
        var seen = Set<String>()
        return pages.map(\.host).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Whether every whitespace-separated term of `query` appears (ignoring case and
    /// accents) in the title, a page's host or title, a question or an answer.
    func matches(_ query: String) -> Bool {
        let terms = query.split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return true }
        let haystack = ([title] + pages.flatMap { [$0.host, $0.title] } + turns.flatMap { [$0.prompt, $0.answer] })
            .joined(separator: "\n")
        return terms.allSatisfy { haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// The plain-text history `load` sends to resume this conversation: each question as
    /// it was sent, and each answer preceded by its step summaries. No tab ids.
    var resumeMessages: [[String: String]] {
        turns.flatMap { turn -> [[String: String]] in
            let question = PCodeBrowserAssistantWire.promptText(turn.prompt, selection: turn.selection)
            var parts: [String] = []
            if !turn.steps.isEmpty {
                let steps = turn.steps.map { step in
                    let mark = step.ok.map { $0 ? "ok" : "failed" } ?? "unfinished"
                    return "- \(step.name) (\(mark))" + (step.summary.map { ": \($0)" } ?? "")
                }
                parts.append("Browser steps:\n" + steps.joined(separator: "\n"))
            }
            if !turn.answer.isEmpty { parts.append(turn.answer) }
            switch turn.state {
            case .done: break
            case .cancelled: parts.append("(The user stopped this request.)")
            case .failed: parts.append("(This request failed: \(turn.error ?? "unknown error").)")
            case .interrupted: parts.append("(This request was interrupted.)")
            }
            return [["role": "user", "text": question], ["role": "assistant", "text": parts.joined(separator: "\n\n")]]
        }
    }

    /// Clipped to the per-turn limits, then the oldest turns dropped until it encodes
    /// within `maxBytes` (one turn always stays).
    func bounded() -> PCodeBrowserAssistantRecord {
        var copy = self
        copy.turns = turns.map { turn in
            var turn = turn
            if turn.answer.count > Self.maxAnswerCharacters {
                turn.answer = String(turn.answer.prefix(Self.maxAnswerCharacters)) + "…"
            }
            turn.steps = turn.steps.suffix(Self.maxStepsPerTurn).map { step in
                var step = step
                step.summary = step.summary.map { String($0.prefix(Self.maxStepSummaryCharacters)) }
                return step
            }
            turn.pages = Array(turn.pages.prefix(Self.maxPages))
            return turn
        }
        // Each turn's encoded size, once; the rest of the record is small next to the cap.
        let encoder = PCodeBrowserAssistantConversationStore.encoder()
        var sizes = copy.turns.map { (try? encoder.encode($0).count) ?? 0 }
        var total = sizes.reduce(0, +) + 4096
        while copy.turns.count > 1, total > Self.maxBytes {
            total -= sizes.removeFirst()
            copy.turns.removeFirst()
        }
        return copy
    }
}

/// Saved conversations on disk, newest first. One shared instance serves every window.
///
/// Files live beside the backend's working directory in pcode's state dir
/// (`$XDG_STATE_HOME/pcode/browser-assistant/conversations`, default `~/.local/state`),
/// the directory 0700 and each file 0600. Writes go to a serial queue in order, so a delete
/// can't be undone by an earlier queued write; quitting drains it.
@MainActor
final class PCodeBrowserAssistantConversationStore: ObservableObject {
    /// Under `xcodebuild test` this is a throwaway directory, never the user's.
    static let shared = PCodeBrowserAssistantConversationStore(
        directory: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
            ? defaultDirectory
            : FileManager.default.temporaryDirectory
                .appendingPathComponent("pcode-browser-assistant-tests-\(ProcessInfo.processInfo.processIdentifier)")
    )
    /// Conversations kept; the least recently updated go first.
    nonisolated static let cap = 100

    nonisolated static var defaultDirectory: URL {
        URL(fileURLWithPath: PCodeBrowserAssistantProcess.workingDirectory).appendingPathComponent("conversations")
    }

    let directory: URL
    private let cap: Int
    /// Newest `updatedAt` first.
    @Published private(set) var records: [PCodeBrowserAssistantRecord] = []
    /// Deleted here (by any window): a window still showing one must not save it back.
    private var deletedIDs: Set<UUID> = []
    /// Conversations created before the last Clear All aren't saved back either.
    private var clearedAt: Date?
    private let writeQueue = DispatchQueue(label: "pcode.browser-assistant.conversations", qos: .utility)
    private var terminateObserver: NSObjectProtocol?

    init(directory: URL, cap: Int = PCodeBrowserAssistantConversationStore.cap) {
        self.directory = directory
        self.cap = cap
        records = Array(Self.load(directory).prefix(cap))
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.flush() } }
    }

    deinit {
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
    }

    func record(id: UUID) -> PCodeBrowserAssistantRecord? { records.first { $0.id == id } }

    /// Records matching `query` (see `PCodeBrowserAssistantRecord.matches`), newest first.
    func search(_ query: String) -> [PCodeBrowserAssistantRecord] { records.filter { $0.matches(query) } }

    /// Adds or replaces `record` (bounded), then prunes the oldest beyond the cap.
    func save(_ record: PCodeBrowserAssistantRecord) {
        guard !deletedIDs.contains(record.id), clearedAt.map({ record.createdAt > $0 }) ?? true else { return }
        let record = record.bounded()
        var all = records.filter { $0.id != record.id }
        all.append(record)
        all.sort { $0.updatedAt > $1.updatedAt }
        let pruned = all.count > cap ? Array(all[cap...]) : []
        records = Array(all.prefix(cap))
        write(record)
        for stale in pruned where stale.id != record.id { remove(stale.id) }
    }

    func delete(id: UUID) {
        deletedIDs.insert(id)
        records.removeAll { $0.id == id }
        remove(id)
    }

    func deleteAll() {
        deletedIDs.formUnion(records.map(\.id))
        clearedAt = Date()
        records = []
        // Strays the list never loaded (unreadable or from a newer app) go too.
        let directory = directory
        writeQueue.async {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "json" || file.pathExtension == "tmp" {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Waits for queued writes and deletes.
    func flush() { writeQueue.sync {} }

    func fileURL(for id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }

    // MARK: Disk

    nonisolated static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    nonisolated static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func write(_ record: PCodeBrowserAssistantRecord) {
        guard let data = try? Self.encoder().encode(record) else { return }
        let directory = directory
        let file = fileURL(for: record.id)
        writeQueue.async {
            let manager = FileManager.default
            try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            // Created 0600 before any byte is written, then renamed over the old file: never
            // readable by others, and never half-written.
            let temp = directory.appendingPathComponent(".\(record.id.uuidString).tmp")
            try? manager.removeItem(at: temp)
            let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { return }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            let written = (try? handle.write(contentsOf: data)) != nil
            try? handle.close()
            if !written || rename(temp.path, file.path) != 0 { try? manager.removeItem(at: temp) }
        }
    }

    private func remove(_ id: UUID) {
        let file = fileURL(for: id)
        writeQueue.async { try? FileManager.default.removeItem(at: file) }
    }

    private static func load(_ directory: URL) -> [PCodeBrowserAssistantRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let decoder = decoder()
        return files.filter { $0.pathExtension == "json" }
            .compactMap { file in
                guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size <= PCodeBrowserAssistantRecord.maxBytes * 2,
                      let data = try? Data(contentsOf: file),
                      let record = try? decoder.decode(PCodeBrowserAssistantRecord.self, from: data),
                      record.version <= PCodeBrowserAssistantRecord.currentVersion,
                      file.lastPathComponent == record.id.uuidString + ".json"
                else { return nil }
                return record
            }
            .sorted { $0.updatedAt > $1.updatedAt }
    }
}
