import AVFoundation
import Combine
import Foundation

/// The audio of one dictation, in the format the recogniser was given. It stays in memory
/// until the dictation lands, so one that is cancelled never reaches the disk.
final class PCodeDictationRecording: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers: [AVAudioPCMBuffer] = []

    /// Called off the main thread, in order. The buffer must not change afterwards.
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock { buffers.append(buffer) }
    }

    /// Writes a WAV file. False when nothing was recorded.
    func write(to url: URL) throws -> Bool {
        let buffers = lock.withLock { self.buffers }
        guard let format = buffers.first?.format else { return false }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(
            forWriting: url, settings: settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        for buffer in buffers { try file.write(from: buffer) }
        return true
    }
}

/// The opt-in dictation log (Settings › Speech, off by default): what was said and what
/// became of it, so mistakes can be traced and changes tried against the user's own voice.
///
/// Each dictation is `<time>-<id>.json` (`Entry`) with its audio in the `.wav` beside it, in
/// `~/.local/state/pcode/dictation`, readable only by the user. Entries expire by age and
/// total size (`prune`). Nothing reads them back but the user.
@MainActor
final class PCodeDictationLog: ObservableObject {
    static let shared = PCodeDictationLog()

    struct Entry: Codable, Equatable {
        var id: String
        var at: Date
        /// What the recogniser wrote.
        var heard: String
        /// `heard` after the learned corrections and name matching: what cleanup was given.
        var corrected: String
        /// The cleanup model's rewrite, before `PCodeSpeechGuard`. Nil when it didn't run.
        var suggested: String?
        /// What the guard let through: the final words.
        var kept: String
        /// The slash command that went into the draft in place of `kept`.
        var command: String?
        /// The whole message the user sent, after any edits. Nil until it is sent.
        var sent: String?
    }

    struct Usage: Equatable {
        var count = 0
        var bytes = 0
    }

    nonisolated static let maxAge: TimeInterval = 90 * 24 * 3600
    nonisolated static let maxBytes = 1_000_000_000

    @Published private(set) var usage = Usage()
    /// Why the last entry couldn't be saved.
    @Published private(set) var problem: String?

    nonisolated let directory: URL
    private let isEnabled: @MainActor () -> Bool
    /// All file work, in order: an entry is written before its `sent` is added to it.
    private let queue = DispatchQueue(label: "com.pcode.dictation-log", qos: .utility)

    private struct Pending {
        weak var target: (any PCodeDictationTarget)?
        var entry: Entry
    }

    private var expiry: Timer?
    /// Landed but not sent yet.
    private var pending: [Pending] = []

    init(
        directory: URL = PCodeDictationLog.defaultDirectory(),
        isEnabled: @escaping @MainActor () -> Bool = { PCodeSpeechPreferences.shared.keepDictations }
    ) {
        self.directory = directory
        self.isEnabled = isEnabled
    }

    nonisolated static func defaultDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let state = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        return URL(fileURLWithPath: state).appendingPathComponent("pcode/dictation", isDirectory: true)
    }

    nonisolated static func newID(at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        return formatter.string(from: date) + "-" + UUID().uuidString.prefix(8).lowercased()
    }

    /// Somewhere to keep the audio of a dictation starting now, or nil when the log is off.
    func recording() -> PCodeDictationRecording? {
        isEnabled() ? PCodeDictationRecording() : nil
    }

    /// Saves a dictation that landed in `target`'s draft, and waits for it to be sent.
    func landed(_ entry: Entry, recording: PCodeDictationRecording, in target: any PCodeDictationTarget) {
        guard isEnabled() else { return }
        pending.removeAll { $0.target == nil }
        pending.append(Pending(target: target, entry: entry))
        write(reportsProblem: true) {
            try FileManager.default.createDirectory(
                at: $0, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var folder = $0
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
            let audio = $0.appendingPathComponent(entry.id + ".wav")
            if try recording.write(to: audio) { try Self.makePrivate(audio) }
            try Self.save(entry, in: $0)
            Self.prune($0)
        }
    }

    /// `target`'s draft was sent as `text`: completes the dictations that went into it.
    func sent(_ text: String, from target: any PCodeDictationTarget) {
        let mine = pending.filter { $0.target === target }
        guard !mine.isEmpty else { return }
        pending.removeAll { $0.target === target || $0.target == nil }
        guard isEnabled() else { return }
        for var entry in mine.map(\.entry) where Self.isPart(entry.command ?? entry.kept, of: text) {
            entry.sent = text
            write {
                // Gone if the user deleted the log in the meantime.
                guard FileManager.default.fileExists(atPath: Self.file(entry.id, in: $0).path) else { return }
                try Self.save(entry, in: $0)
            }
        }
    }

    /// `target`'s draft was emptied without being sent: what comes next is another message.
    /// (⌘Z can bring the words back, but a missing `sent` is better than a wrong one.)
    func draftEmptied(_ target: any PCodeDictationTarget) {
        pending.removeAll { $0.target === target || $0.target == nil }
    }

    /// The draft moved to another composer.
    func moved(from old: any PCodeDictationTarget, to new: any PCodeDictationTarget) {
        for index in pending.indices where pending[index].target === old { pending[index].target = new }
    }

    /// Whether at least half of a dictation's words are in what was sent. Fewer, and the user
    /// more likely replaced them with something else than corrected them.
    nonisolated static func isPart(_ dictated: String, of sent: String) -> Bool {
        let words = Set(PCodeSpeechGuard.tokens(dictated).map(\.key).filter { !$0.isEmpty })
        let kept = words.intersection(PCodeSpeechGuard.tokens(sent).map(\.key))
        return !words.isEmpty && kept.count * 2 >= words.count
    }

    /// Deletes every saved dictation.
    func deleteAll() {
        pending = []
        write { directory in
            for file in Self.files(in: directory) { try FileManager.default.removeItem(at: file.url) }
        }
    }

    /// Clears out expired entries now and twice a day, even with the log off, so turning it
    /// off doesn't keep old recordings for ever.
    func startExpiry() {
        refresh()
        guard expiry == nil else { return }
        let timer = Timer(timeInterval: 12 * 3600, repeats: true) { _ in
            MainActor.assumeIsolated { PCodeDictationLog.shared.refresh() }
        }
        timer.tolerance = 3600
        RunLoop.main.add(timer, forMode: .common)
        expiry = timer
    }

    /// Drops expired entries and counts the rest.
    func refresh() {
        write { Self.prune($0) }
    }

    /// Waits for the file work so far (tests).
    func flush() async {
        await withCheckedContinuation { done in queue.async { done.resume() } }
    }

    /// Only saving a dictation reports a problem or clears the last one.
    private func write(reportsProblem: Bool = false, _ work: @escaping @Sendable (URL) throws -> Void) {
        let directory = directory
        queue.async {
            var problem: String?
            do { try work(directory) } catch { problem = error.localizedDescription }
            let files = Self.files(in: directory)
            let usage = Usage(
                count: files.filter { $0.url.pathExtension == "json" }.count, bytes: files.reduce(0) { $0 + $1.bytes })
            DispatchQueue.main.async { [weak self] in
                self?.usage = usage
                if reportsProblem { self?.problem = problem }
            }
        }
    }

    // MARK: Files

    private nonisolated static func file(_ id: String, in directory: URL) -> URL {
        directory.appendingPathComponent(id + ".json")
    }

    private nonisolated static func makePrivate(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private nonisolated static func save(_ entry: Entry, in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let url = file(entry.id, in: directory)
        try encoder.encode(entry).write(to: url, options: .atomic)
        try makePrivate(url)
    }

    /// The log's own files, oldest first (their names start with the time).
    private nonisolated static func files(in directory: URL) -> [(url: URL, bytes: Int, modified: Date)] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let found = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        return found.filter { ["json", "wav"].contains($0.pathExtension) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map {
                let values = try? $0.resourceValues(forKeys: keys)
                return ($0, values?.fileSize ?? 0, values?.contentModificationDate ?? .distantPast)
            }
    }

    /// Deletes entries older than `maxAge`, then the oldest ones until `maxBytes` is met.
    nonisolated static func prune(
        _ directory: URL, now: Date = Date(), maxAge: TimeInterval = maxAge, maxBytes: Int = maxBytes
    ) {
        let entries = Dictionary(grouping: files(in: directory)) { $0.url.deletingPathExtension().lastPathComponent }
        var total = entries.values.joined().reduce(0) { $0 + $1.bytes }
        for (_, files) in entries.sorted(by: { $0.key < $1.key }) {
            let newest = files.map(\.modified).max() ?? .distantPast
            guard total > maxBytes || now.timeIntervalSince(newest) > maxAge else { continue }
            for file in files { try? FileManager.default.removeItem(at: file.url) }
            total -= files.reduce(0) { $0 + $1.bytes }
        }
    }
}
