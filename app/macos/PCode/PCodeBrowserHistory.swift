import AppKit
import Foundation

/// One visited page in a browser profile's history.
struct PCodeBrowserHistoryEntry: Codable, Equatable, Sendable {
    /// The page's URL without its fragment, so `#section` links don't add rows.
    var url: String
    var title: String
    var lastVisit: Date
    var visitCount: Int
}

/// Per-profile visit history for the side-pane browser, feeding the address
/// bar's suggestions.
///
/// Only http(s) main-frame commits should be recorded (others are ignored).
/// Each profile is one JSON file, `<profile-id>.json`, in `directory`
/// (`~/Library/Application Support/<bundle id>/browser-history` by default),
/// loaded on first use and written a moment after the last change, and on quit.
@MainActor
final class PCodeBrowserHistory {
    /// Under `xcodebuild test` this is a throwaway directory, so tests that load pages
    /// through the default tab never touch real history.
    static let shared = PCodeBrowserHistory(
        directory: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
            ? defaultDirectory
            : FileManager.default.temporaryDirectory
                .appendingPathComponent("pcode-browser-history-tests-\(ProcessInfo.processInfo.processIdentifier)")
    )
    /// Entries kept per profile; the least recently visited go first.
    nonisolated static let cap = 5_000

    nonisolated static var defaultDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.pcode.terminal")
            .appendingPathComponent("browser-history")
    }

    /// Separate files and caches keep agent visits out of address bar suggestions,
    /// even when the same URL was also visited by the user.
    private(set) lazy var agentHistory = PCodeBrowserHistory(
        directory: directory.appendingPathComponent("agent", isDirectory: true),
        cap: cap, saveDelay: saveDelay, now: now
    )

    let directory: URL
    private let cap: Int
    private let saveDelay: TimeInterval
    private let now: () -> Date
    /// Loaded profiles, keyed by URL.
    private var profiles: [UUID: [String: PCodeBrowserHistoryEntry]] = [:]
    private var dirty: Set<UUID> = []
    private var pendingSave: DispatchWorkItem?
    /// When the oldest unsaved change was made; a steady stream of changes
    /// can't put the write off past `maxSaveDelay` from it.
    private var dirtySince: Date?
    private static let maxSaveDelay: TimeInterval = 10
    private var terminateObserver: NSObjectProtocol?
    private static let writeQueue = DispatchQueue(label: "pcode.browser-history.write", qos: .utility)

    init(
        directory: URL = PCodeBrowserHistory.defaultDirectory,
        cap: Int = PCodeBrowserHistory.cap,
        saveDelay: TimeInterval = 1.0,
        now: @escaping () -> Date = Date.init
    ) {
        self.directory = directory
        self.cap = cap
        self.saveDelay = saveDelay
        self.now = now
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.flush(synchronously: true) }
    }

    deinit {
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
    }

    /// The key a URL is stored under (no fragment, no `user:password@`, no
    /// credential-like query parameters), or nil for non-http(s) URLs.
    nonisolated static func key(for url: URL) -> String? {
        key(for: url, depth: 0)
    }

    nonisolated static func key(for url: URL, depth: Int) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.fragment = nil
        components.user = nil
        components.password = nil
        if depth > 2 {
            components.percentEncodedQuery = nil
            return components.string
        }
        guard let query = components.percentEncodedQuery else { return components.string }
        // Filtered as text: the percent-encoded setters trap on characters WebKit leaves
        // unescaped in queries (`|`, `{`, a bare `%`).
        let pairs = query.split(separator: "&", omittingEmptySubsequences: false)
        var kept: [String] = []
        for pair in pairs {
            let eqIndex = pair.firstIndex(of: "=")
            let rawName = String(eqIndex.map { pair[..<$0] } ?? pair)
            if isSensitiveQueryName(rawName) { continue }
            if let eqIndex {
                let rawVal = String(pair[pair.index(after: eqIndex)...])
                if let decoded = rawVal.removingPercentEncoding,
                   (decoded.lowercased().hasPrefix("http://") || decoded.lowercased().hasPrefix("https://"))
                {
                    let scrubbed: String
                    if let nestedURL = URL(string: decoded), let nestedKey = key(for: nestedURL, depth: depth + 1) {
                        scrubbed = nestedKey
                    } else {
                        scrubbed = stripMalformedURLFallback(decoded)
                    }
                    if scrubbed != decoded {
                        if let reencoded = scrubbed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=#+"))) {
                            kept.append("\(rawName)=\(reencoded)")
                        }
                        continue
                    }
                }
            }
            kept.append(String(pair))
        }
        components.percentEncodedQuery = nil
        guard let base = components.string else { return nil }
        return kept.isEmpty ? base : base + "?" + kept.joined(separator: "&")
    }

    private nonisolated static func stripMalformedURLFallback(_ raw: String) -> String {
        var base = raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
        base = base.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? base
        if let schemeEnd = base.range(of: "://") {
            let afterScheme = base[schemeEnd.upperBound...]
            let pathStart = afterScheme.firstIndex(of: "/") ?? afterScheme.endIndex
            let authority = afterScheme[..<pathStart]
            if let atIdx = authority.lastIndex(of: "@") {
                return String(base[..<schemeEnd.upperBound]) + String(afterScheme[afterScheme.index(after: atIdx)...])
            }
        }
        return base
    }

    /// Query parameter names that carry one-time codes, tokens or secrets (OAuth callbacks,
    /// magic links, signed URLs, password resets), matched case-insensitively.
    private nonisolated static let sensitiveQueryNames: Set<String> = [
        "code", "token", "access_token", "id_token", "refresh_token", "auth", "key",
        "sig", "signature", "password", "passwd", "pwd", "pass", "passcode", "secret",
        "reset", "reset_token", "otp", "totp", "mfa", "2fa", "pin", "jwt", "session",
        "sessionid", "sid", "jsessionid", "phpsessid", "code_verifier", "magic",
        "magic_link", "credential", "credentials", "apikey", "bearer", "cookie",
        "nonce", "assertion", "saml", "ticket", "grant", "cvv", "cvc",
    ]

    private nonisolated static let sensitiveQueryWords: Set<String> = [
        "token", "secret", "password", "passwd", "pwd", "passcode", "otp", "totp",
        "mfa", "2fa", "apikey", "jwt", "bearer", "credential", "credentials",
        "signature", "cookie", "magic", "reset", "saml", "jsessionid", "phpsessid",
        "verifier",
    ]

    private nonisolated static let sensitiveCodePrefixes: Set<String> = [
        "auth", "authorization", "verify", "verification", "security", "otp", "totp",
        "mfa", "2fa", "pass", "login", "confirm", "confirmation", "reset", "access",
        "secret", "recovery", "backup", "challenge", "invite", "device", "user",
        "one", "time", "pin", "email", "sms",
    ]

    private nonisolated static let sensitiveKeyPrefixes: Set<String> = [
        "api", "access", "auth", "secret", "private", "session", "client", "signing",
        "master", "encryption",
    ]

    /// Splits snake_case, kebab-case, dot.case, bracket[notation], and camelCase/ACRONYMWord
    /// parameter names into lowercase words.
    private nonisolated static func queryNameWords(_ raw: String) -> [String] {
        let chars = Array(raw)
        var words: [String] = []
        var current = ""
        for i in chars.indices {
            let ch = chars[i]
            if ch == "_" || ch == "-" || ch == "." || ch == "[" || ch == "]" {
                if !current.isEmpty {
                    words.append(current.lowercased())
                    current = ""
                }
                continue
            }
            let nextIsLower = (i + 1 < chars.count) && chars[i + 1].isLowercase
            if ch.isUppercase && !current.isEmpty {
                let last = current.last!
                if last.isLowercase || last.isNumber || (last.isUppercase && nextIsLower) {
                    words.append(current.lowercased())
                    current = String(ch)
                    continue
                }
            }
            current.append(ch)
        }
        if !current.isEmpty { words.append(current.lowercased()) }
        return words
    }

    /// Whether history and agent-facing URLs drop query parameter `name`: passwords, tokens,
    /// OTP/auth codes, secrets, session IDs, and API/signing keys.
    nonisolated static func isSensitiveQueryName(_ name: String) -> Bool {
        let decoded = name.removingPercentEncoding ?? name
        let lower = decoded.lowercased()
        if sensitiveQueryNames.contains(lower) || lower.hasSuffix("_token") {
            return true
        }
        let words = queryNameWords(decoded)
        if words.isEmpty { return false }
        if words.contains(where: sensitiveQueryWords.contains) {
            return true
        }
        if words.last == "code", words.dropLast().contains(where: sensitiveCodePrefixes.contains) {
            return true
        }
        if words.last == "key", words.dropLast().contains(where: sensitiveKeyPrefixes.contains) {
            return true
        }
        if words.last == "id", words.dropLast().contains("session") {
            return true
        }
        return false
    }

    /// Records a visit: bumps the count and last-visit time of an existing
    /// URL, or adds it. A non-empty `title` replaces the stored one.
    func record(url: URL, title: String?, profileID: UUID) {
        guard let key = Self.key(for: url) else { return }
        var entries = load(profileID)
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if var entry = entries[key] {
            entry.visitCount += 1
            entry.lastVisit = now()
            if !title.isEmpty { entry.title = title }
            entries[key] = entry
        } else {
            entries[key] = PCodeBrowserHistoryEntry(url: key, title: title, lastVisit: now(), visitCount: 1)
            if entries.count > cap {
                let overflow = entries.count - cap
                for stale in entries.values.sorted(by: { $0.lastVisit < $1.lastVisit }).prefix(overflow) {
                    entries[stale.url] = nil
                }
            }
        }
        store(entries, for: profileID)
    }

    /// Sets the title of an already recorded URL without counting a visit,
    /// for titles that arrive after the commit.
    func updateTitle(_ title: String, for url: URL, profileID: UUID) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let key = Self.key(for: url) else { return }
        var entries = load(profileID)
        guard var entry = entries[key], entry.title != title else { return }
        entry.title = title
        entries[key] = entry
        store(entries, for: profileID)
    }

    /// Every entry, most recently visited first.
    func entries(profileID: UUID) -> [PCodeBrowserHistoryEntry] {
        load(profileID).values.sorted { $0.lastVisit > $1.lastVisit }
    }

    /// Profile deletion and privacy settings clear both histories, even before either has loaded.
    func clearAllHistory(profileID: UUID) {
        clear(profileID: profileID)
        agentHistory.clear(profileID: profileID)
    }

    /// Forgets this history only and deletes its file.
    func clear(profileID: UUID) {
        profiles[profileID] = [:]
        dirty.remove(profileID)
        // On the write queue, so a write already queued can't bring the file back.
        let file = fileURL(for: profileID)
        Self.writeQueue.sync { try? FileManager.default.removeItem(at: file) }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self, userInfo: ["profileID": profileID])
    }

    /// Forgets the given entries (by their stored `url`) from a profile's history.
    func remove(urls: [String], profileID: UUID) {
        var entries = load(profileID)
        let before = entries.count
        for url in urls { entries[url] = nil }
        guard entries.count != before else { return }
        store(entries, for: profileID)
    }

    /// Posted on the main thread after a profile's history changes; `userInfo["profileID"]` names it.
    static let didChangeNotification = Notification.Name("PCodeBrowserHistoryDidChange")

    // MARK: Suggestions

    /// The best matches for address-bar input: every word of `query` must
    /// match the URL (scheme and `www.` aside) or the title, as a substring
    /// or as joined word prefixes (`PCodePickMatch.fuzzy`). Ranked by match
    /// quality first. Within a tier, decay frequency over a fortnight and give
    /// saved sites a lasting boost. Never synthesize visits from bookmarks.
    func suggestions(for query: String, profileID: UUID, limit: Int = 8,
                     boosts: [String: Double] = [:]) -> [PCodeBrowserHistoryEntry] {
        let terms = PCodePickMatch.terms(query)
        guard !terms.isEmpty, limit > 0 else { return [] }
        let time = now()
        var scored: [(score: Int, weight: Double, entry: PCodeBrowserHistoryEntry)] = []
        for entry in load(profileID).values {
            guard let score = Self.score(terms: terms, entry: entry) else { continue }
            let days = max(0, time.timeIntervalSince(entry.lastVisit)) / 86_400
            let frequency = log2(1 + Double(max(1, entry.visitCount))) / (1 + days / 14)
            scored.append((score, frequency + boosts[entry.url, default: 0], entry))
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
            if lhs.entry.lastVisit != rhs.entry.lastVisit { return lhs.entry.lastVisit > rhs.entry.lastVisit }
            return lhs.entry.url < rhs.entry.url
        }
        return scored.prefix(limit).map(\.entry)
    }

    /// Lower is better; nil if some term matches neither URL nor title.
    static func score(terms: [String], entry: PCodeBrowserHistoryEntry) -> Int? {
        let url = PCodePickMatch.casefold(displayURL(entry.url))
        let title = PCodePickMatch.casefold(entry.title)
        let urlScalars = Array(url.unicodeScalars)
        let titleScalars = Array(title.unicodeScalars)
        var total = 0
        for term in terms {
            let termScalars = Array(term.unicodeScalars)
            if url.hasPrefix(term) {
                total += 0
            } else if PCodePickMatch.contains(urlScalars, termScalars)
                || PCodePickMatch.contains(titleScalars, termScalars) {
                total += 1
            } else if PCodePickMatch.fuzzy(term, url) || PCodePickMatch.fuzzy(term, title) {
                total += 2
            } else {
                return nil
            }
        }
        return total
    }

    /// `https://www.example.com/a` as matched and shown: `example.com/a`.
    nonisolated static func displayURL(_ url: String) -> String {
        var text = Substring(url)
        if let range = text.range(of: "://") { text = text[range.upperBound...] }
        if text.lowercased().hasPrefix("www.") { text = text.dropFirst(4) }
        return String(text)
    }

    // MARK: Persistence

    private struct File: Codable {
        var version = 1
        var entries: [PCodeBrowserHistoryEntry]
    }

    func fileURL(for profileID: UUID) -> URL {
        directory.appendingPathComponent(profileID.uuidString + ".json")
    }

    private func load(_ profileID: UUID) -> [String: PCodeBrowserHistoryEntry] {
        if let loaded = profiles[profileID] { return loaded }
        var entries: [String: PCodeBrowserHistoryEntry] = [:]
        var rekeyed = false
        if let data = try? Data(contentsOf: fileURL(for: profileID)),
           let file = try? JSONDecoder().decode(File.self, from: data) {
            for var entry in file.entries {
                // Entries saved under an older key (with a token in the query, say) move
                // to today's key, merging with any entry already there.
                guard let key = URL(string: entry.url).flatMap(Self.key(for:)) else {
                    rekeyed = true
                    continue
                }
                if key != entry.url {
                    rekeyed = true
                    entry.url = key
                }
                if let existing = entries[key] {
                    let entryIsNewer = entry.lastVisit > existing.lastVisit
                    var merged = entryIsNewer ? entry : existing
                    let other = entryIsNewer ? existing : entry
                    merged.visitCount = existing.visitCount + entry.visitCount
                    if merged.title.isEmpty { merged.title = other.title }
                    entry = merged
                }
                entries[key] = entry
            }
        }
        profiles[profileID] = entries
        if rekeyed { store(entries, for: profileID) }
        return entries
    }

    private func store(_ entries: [String: PCodeBrowserHistoryEntry], for profileID: UUID) {
        profiles[profileID] = entries
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self, userInfo: ["profileID": profileID])
        dirty.insert(profileID)
        let started = dirtySince ?? Date()
        dirtySince = started
        let delay = min(saveDelay, max(0, Self.maxSaveDelay - Date().timeIntervalSince(started)))
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Writes changed profiles now. Writes go to a background queue unless
    /// `synchronously` (quit, tests).
    func flush(synchronously: Bool = false) {
        pendingSave?.cancel()
        pendingSave = nil
        dirtySince = nil
        let writes: [(URL, Data)] = dirty.compactMap { id in
            let entries = (profiles[id] ?? [:]).values.sorted { $0.lastVisit > $1.lastVisit }
            guard let data = try? JSONEncoder().encode(File(entries: entries)) else { return nil }
            return (fileURL(for: id), data)
        }
        dirty.removeAll()
        guard !writes.isEmpty else { return }
        let directory = directory
        let write = {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (url, data) in writes { try? data.write(to: url, options: .atomic) }
        }
        if synchronously {
            Self.writeQueue.sync(execute: write)
        } else {
            Self.writeQueue.async(execute: write)
        }
    }
}
