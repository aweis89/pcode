import AppKit

/// Makes commit hashes the model writes as plain text (`` `4a47e980` ``) open that commit's diff.
///
/// Like `PathLink`, rendering only marks hash-shaped words with a `pcode-commit:` link. Whether
/// one names a commit in the session's repository is asked of Git once its row is on screen
/// (`TranscriptReferences`); until it is known to, the word is plain text.
///
/// An 8 or 12 digit hash is also shaped like a backlog task ID and carries that marker
/// (`TaskLink`). The task wins when there is one (`resolvedLinkURL(_:in:)`).
enum CommitLink {
    static let scheme = "pcode-commit"

    private static let hashRegex = try! NSRegularExpression(pattern: #"^[0-9a-f]{7,40}$"#)
    private static let proseRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_@#/.\-])[0-9a-f]{7,40}(?![A-Za-z0-9_/\-]|\.[A-Za-z0-9])"#)

    /// Hash-shaped: 7 to 40 lowercase hex digits with both a letter and a digit, so numbers
    /// (`20261224`) and words (`defaced`) don't count.
    static func isHash(_ text: String) -> Bool {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return hashRegex.firstMatch(in: text, range: range) != nil
            && text.contains(where: \.isNumber) && text.contains(where: \.isLetter)
    }

    /// A rendering-time marker for `text` when it is shaped like a commit hash, else `nil`.
    static func markerURL(forText text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return isHash(trimmed) ? URL(string: "\(scheme):\(trimmed)") : nil
    }

    static func isMarker(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme
    }

    /// The hash a commit marker, or a task marker that could be one, names.
    static func hash(from url: URL) -> String? {
        guard isMarker(url) || TaskLink.isMarker(url) else { return nil }
        let text = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? ""
        return isHash(text) ? text : nil
    }

    /// Splits plain prose into hash-shaped words.
    static func hashRanges(in text: String) -> [(range: NSRange, url: URL)] {
        let ns = text as NSString
        guard ns.length >= 7 else { return [] }
        return proseRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            markerURL(forText: ns.substring(with: match.range)).map { (match.range, $0) }
        }
    }

    /// The commit link a marker stands for, once the nearest enclosing `CommitLinkResolving`
    /// view knows that commit.
    static func resolvedLinkURL(_ url: URL, in view: NSView) -> URL? {
        guard let hash = hash(from: url) else { return nil }
        var ancestor: NSView? = view
        while let current = ancestor {
            if let resolver = current as? CommitLinkResolving {
                return resolver.hasCommitLink(hash: hash) ? markerURL(forText: hash) : nil
            }
            ancestor = current.superview
        }
        return nil
    }
}

/// A view that can tell whether a hash written in its text names a commit it can open.
protocol CommitLinkResolving: AnyObject {
    func hasCommitLink(hash: String) -> Bool
}

/// Text the renderer marked as a possible reference, and what it opens.
enum ReferenceLink {
    static func isMarker(_ url: URL) -> Bool {
        PathLink.isMarker(url) || TaskLink.isMarker(url) || CommitLink.isMarker(url)
    }

    /// What `url` opens from text in `view`: a marker only while it names a real file, task or
    /// commit, and any other link only when it is allowed.
    static func resolvedLinkURL(_ url: URL, in view: NSView) -> URL? {
        if PathLink.isMarker(url) { return PathLink.resolvedLinkURL(url, in: view) }
        guard isMarker(url) else { return TranscriptMarkdown.isAllowedLinkURL(url) ? url : nil }
        if TaskLink.isMarker(url), let task = TaskLink.resolvedLinkURL(url, in: view) { return task }
        return CommitLink.resolvedLinkURL(url, in: view)
    }

    static func markers(in text: NSAttributedString, key: NSAttributedString.Key = .link) -> Set<URL> {
        var found: Set<URL> = []
        text.enumerateAttribute(key, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if let url = value as? URL, isMarker(url) { found.insert(url) }
        }
        return found
    }
}

/// Which of the hashes answers mention are commits, by directory. Commits don't stop existing,
/// so a hit is kept; a miss is asked about again later, since the model can name a commit
/// just before Git can see it.
@MainActor
final class CommitLookup {
    static let shared = CommitLookup()
    static let missLifetime: TimeInterval = 30

    typealias Find = @Sendable (_ hashes: [String], _ directory: String) async -> Set<String>?

    private struct Key: Hashable { let directory: String; let hash: String }
    private let find: Find
    private var known: Set<Key> = []
    private var askedAt: [Key: Date] = [:]
    /// The lookup under way for each, so another transcript naming the same hash waits for it.
    private var asking: [Key: Task<Void, Never>] = [:]

    init(find: @escaping Find = { await GitDiffProvider().existingCommits($0, in: $1) }) {
        self.find = find
    }

    func isKnown(_ hash: String, in directory: String) -> Bool {
        known.contains(Key(directory: directory, hash: hash))
    }

    /// Those of `hashes` that are commits in `directory`'s repository.
    func check(_ hashes: Set<String>, in directory: String, now: Date = Date()) async -> Set<String> {
        let underway = hashes.compactMap { asking[Key(directory: directory, hash: $0)] }
        let due = hashes.filter { hash in
            let key = Key(directory: directory, hash: hash)
            guard !known.contains(key), asking[key] == nil else { return false }
            return askedAt[key].map { now.timeIntervalSince($0) >= Self.missLifetime } ?? true
        }
        if !due.isEmpty {
            let keys = due.map { Key(directory: directory, hash: $0) }
            let lookup = Task {
                for hash in await find(due.sorted(), directory) ?? [] {
                    known.insert(Key(directory: directory, hash: hash))
                }
                for key in keys { asking[key] = nil }
            }
            for key in keys {
                askedAt[key] = now
                asking[key] = lookup
            }
            await lookup.value
        }
        for lookup in underway { await lookup.value }
        return hashes.filter { isKnown($0, in: directory) }
    }
}
