import AppKit

/// Makes backlog task IDs the model writes as plain text ("Backlog task filed (3552b884)")
/// open that task's detail sheet.
///
/// Like `PCodePathLink`, rendering only marks ID-shaped words (8 or 12 lowercase hex digits,
/// the shapes `pcode.tasks.new_task_id` produces) with a `pcode-task:` link. Whether a word
/// names a real task is decided when the pointer reaches it (`resolvedLinkURL(_:in:)`), against
/// the hosting view's project board, so commit SHAs and other hex stay plain text.
enum PCodeTaskLink {
    static let scheme = "pcode-task"

    /// A rendering-time marker for `text` when it is shaped like a task ID, else `nil`.
    static func markerURL(forText text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = trimmed as NSString
        guard ns.length == 8 || ns.length == 12,
              idRegex.firstMatch(in: trimmed, options: .anchored, range: NSRange(location: 0, length: ns.length))?
                .range.length == ns.length
        else { return nil }
        return URL(string: "\(scheme):\(trimmed)")
    }

    static func isMarker(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme
    }

    /// The task ID a marker names, else `nil`.
    static func taskID(from url: URL) -> String? {
        guard isMarker(url) else { return nil }
        let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? ""
        return markerURL(forText: id) == nil ? nil : id
    }

    private static let idRegex = try! NSRegularExpression(pattern: #"[0-9a-f]{12}|[0-9a-f]{8}"#)

    /// Whole ID-shaped words: not part of a longer identifier, path, or hex run. Sentence
    /// punctuation and wrapping brackets or quotes may sit next to them.
    private static let proseRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_@#/.\-])(?:[0-9a-f]{12}|[0-9a-f]{8})(?![A-Za-z0-9_/\-]|\.[A-Za-z0-9])"#)

    /// Splits plain prose into task-ID-shaped words.
    static func idRanges(in text: String) -> [(range: NSRange, url: URL)] {
        let ns = text as NSString
        guard ns.length >= 8 else { return [] }
        return proseRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            markerURL(forText: ns.substring(with: match.range)).map { (match.range, $0) }
        }
    }

    /// `url` unchanged unless it is a marker; a marker stays a link only while the nearest
    /// enclosing `PCodeTaskLinkResolving` view knows a task with that ID.
    static func resolvedLinkURL(_ url: URL, in view: NSView) -> URL? {
        guard isMarker(url) else { return url }
        guard let id = taskID(from: url) else { return nil }
        var ancestor: NSView? = view
        while let current = ancestor {
            if let resolver = current as? PCodeTaskLinkResolving {
                return resolver.hasTaskLink(id: id) ? url : nil
            }
            ancestor = current.superview
        }
        return nil
    }
}

/// A view that can tell whether a task ID written in its text names a task on its board.
protocol PCodeTaskLinkResolving: AnyObject {
    func hasTaskLink(id: String) -> Bool
}
