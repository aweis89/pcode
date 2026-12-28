import AppKit

/// Makes file paths the model writes as plain text (`src/app.py:42`, `` `README.md` ``) clickable.
///
/// Rendering only marks path-shaped spans with a `pcode-path:` link and never touches the disk,
/// so streaming stays cheap and no session directory has to reach the Markdown renderer. The
/// marker is resolved against the hosting view's base directories when the pointer is over it
/// or it is clicked (`resolvedLinkURL(_:in:)`): an existing file becomes an ordinary `file://`
/// URL (with an `#L12-L30` fragment for a line suffix), and anything else is no link at all.
enum PathLink {
    static let scheme = "pcode-path"

    struct Candidate: Equatable {
        let path: String
        let startLine: Int?
        let endLine: Int?
    }

    /// A rendering-time marker for `text` when it looks like a file path, else `nil`.
    static func markerURL(forPathText text: String) -> URL? {
        guard let candidate = candidate(in: text) else { return nil }
        return markerURL(path: candidate.path, startLine: candidate.startLine, endLine: candidate.endLine)
    }

    /// A marker for a link written with a bare path. Being in a link says it is a path, so unlike
    /// one in the text it may have spaces.
    static func markerURL(forLinkTo destination: String) -> URL? {
        guard let whole = destination.removingPercentEncoding, !whole.contains("\0") else { return nil }
        if let marker = markerURL(forPathText: whole) { return marker }
        // Without `#results`, a place in the file. A `#` in its name is written `%23`.
        let file = destination.prefix { $0 != "#" }
        guard let written = String(file).removingPercentEncoding else { return nil }
        if let marker = markerURL(forPathText: written) { return marker }
        let (path, startLine, endLine) = splitLines(from: written)
        guard path.hasPrefix("/") || path.hasPrefix("~/"), !path.hasPrefix("//") else { return nil }
        return markerURL(path: path, startLine: startLine, endLine: endLine)
    }

    static func markerURL(path: String, startLine: Int?, endLine: Int?) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.path = path
        if let startLine {
            components.fragment = endLine.map { "L\(startLine)-L\($0)" } ?? "L\(startLine)"
        }
        return components.url
    }

    static func isMarker(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme
    }

    /// `text` without path, task or commit markers, for SwiftUI `Text`, which would draw them as dead links.
    static func removingMarkers(from text: NSAttributedString) -> NSAttributedString {
        let copy = NSMutableAttributedString(attributedString: text)
        copy.enumerateAttribute(.link, in: NSRange(location: 0, length: copy.length)) { value, range, _ in
            if let url = value as? URL, ReferenceLink.isMarker(url) {
                copy.removeAttribute(.link, range: range)
            }
        }
        return copy
    }

    // MARK: Detection

    private static let suffixRegex = try! NSRegularExpression(
        pattern: #"(?::(\d+)(?::\d+)?(?:-(\d+))?|#L(\d+)(?:C\d+)?(?:-L?(\d+)(?:C\d+)?)?)$"#)
    private static let pathRegex = try! NSRegularExpression(
        pattern: #"^(?:~/|\.{1,2}/|/)?[A-Za-z0-9_@+.][A-Za-z0-9._@+\-/]*$"#)
    private static let extensionRegex = try! NSRegularExpression(
        pattern: #"\.[A-Za-z0-9]{0,9}[A-Za-z][A-Za-z0-9]{0,9}$"#)

    /// The path in `text`, and the lines its suffix names.
    private static func splitLines(from text: String) -> (path: String, startLine: Int?, endLine: Int?) {
        var path = text
        var startLine: Int?
        var endLine: Int?
        let ns = path as NSString
        if let match = suffixRegex.firstMatch(in: path, range: NSRange(location: 0, length: ns.length)) {
            func group(_ index: Int) -> Int? {
                let range = match.range(at: index)
                return range.location == NSNotFound ? nil : Int(ns.substring(with: range))
            }
            startLine = group(1) ?? group(3)
            endLine = group(2) ?? group(4)
            path = ns.substring(to: match.range.location)
        }
        if let start = startLine {
            if start < 1 {
                startLine = nil
                endLine = nil
            } else if let end = endLine, end < start {
                endLine = nil
            }
        }
        return (path, startLine, endLine)
    }

    /// Parses `text` (one inline-code span or one whitespace-free word) as a path with an
    /// optional `:line`, `:line:col`, `:start-end` or `#Lstart-Lend` suffix. A path must contain
    /// a `/` or end in a file extension; whether it exists is decided later, at hover time.
    static func candidate(in text: String) -> Candidate? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512,
              !trimmed.contains(where: \.isWhitespace),
              !trimmed.contains("://")
        else { return nil }

        // pcode's own `@path` references (⌘L) name the path after the `@`.
        let named = trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
        let (path, startLine, endLine) = splitLines(from: named)

        let pathNS = path as NSString
        let fullRange = NSRange(location: 0, length: pathNS.length)
        guard !path.isEmpty,
              !path.hasPrefix("//"),
              !path.contains("//"),
              pathRegex.firstMatch(in: path, range: fullRange) != nil
        else { return nil }
        let lastComponent = (path as NSString).lastPathComponent
        let hasExtension = extensionRegex.firstMatch(
            in: lastComponent, range: NSRange(location: 0, length: (lastComponent as NSString).length)) != nil
        // `a/b` style words ("and/or", "I/O") pass here and fail the existence check later.
        guard path.contains("/") || hasExtension else { return nil }
        // A bare `.md` or `...` is punctuation, not a file.
        guard lastComponent.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return Candidate(path: path, startLine: startLine, endLine: endLine)
    }

    /// Splits plain prose into path-shaped words and the text between them. Wrapping brackets,
    /// quotes and trailing sentence punctuation stay outside the link.
    static func pathRanges(in text: String) -> [(range: NSRange, url: URL)] {
        let ns = text as NSString
        guard ns.length > 0, text.contains("/") || text.contains(".") else { return [] }
        var results: [(NSRange, URL)] = []
        let leading = CharacterSet(charactersIn: "([{<\"'`")
        let trailing = CharacterSet(charactersIn: ")]}>\"'`.,;:!?")
        var location = 0
        while location < ns.length {
            let whitespace = ns.rangeOfCharacter(
                from: .whitespacesAndNewlines,
                range: NSRange(location: location, length: ns.length - location))
            let end = whitespace.location == NSNotFound ? ns.length : whitespace.location
            var start = location
            var stop = end
            while start < stop, let scalar = UnicodeScalar(ns.character(at: start)), leading.contains(scalar) {
                start += 1
            }
            while stop > start, let scalar = UnicodeScalar(ns.character(at: stop - 1)), trailing.contains(scalar) {
                stop -= 1
            }
            if stop > start {
                let range = NSRange(location: start, length: stop - start)
                let word = ns.substring(with: range)
                // Most prose words have neither; skip the regexes for them.
                if word.contains("/") || word.contains("."), let url = markerURL(forPathText: word) {
                    results.append((range, url))
                }
            }
            location = whitespace.location == NSNotFound ? ns.length : whitespace.location + whitespace.length
        }
        return results
    }

    // MARK: Resolution

    /// The `file://` URL for a marker whose path names an existing file the inspector can show
    /// (absolute, `~/`, or relative to the first of `baseDirectories` that has it), else `nil`.
    /// Only viewable text qualifies: a click on anything else would fall through to the system
    /// opener, which runs a binary or `.jar` the model merely mentioned.
    static func resolve(
        _ marker: URL,
        baseDirectories: [String],
        isViewableFile: (String) -> Bool = ExternalEditor.canOpenInInspectorFiles(atPath:)
    ) -> URL? {
        guard isMarker(marker) else { return nil }
        // URLComponents reads a host-less `pcode-path:src/a.py#L4` reliably; `URL.path` and
        // `URL.fragment` may not.
        let components = URLComponents(url: marker, resolvingAgainstBaseURL: false)
        guard let raw = components?.path,
              !raw.isEmpty, !raw.contains("\0") else { return nil }

        let candidates: [String]
        if raw.hasPrefix("/") {
            candidates = [raw]
        } else if raw.hasPrefix("~/") {
            candidates = [NSHomeDirectory() + String(raw.dropFirst())]
        } else {
            candidates = baseDirectories
                .filter { $0.hasPrefix("/") }
                .map { ($0 as NSString).appendingPathComponent(raw) }
        }
        for candidate in candidates {
            let standardized = (candidate as NSString).standardizingPath
            guard isViewableFile(standardized) else { continue }
            var string = URL(fileURLWithPath: standardized).absoluteString
            if let fragment = components?.fragment, !fragment.isEmpty {
                string += "#" + fragment
            }
            return URL(string: string)
        }
        return nil
    }

    /// `url` unchanged unless it is a marker; a marker resolves against the nearest enclosing
    /// `PathLinkResolving` view's base directories (or only as an absolute path), with
    /// recent answers cached because the pointer asks on every mouse move.
    static func resolvedLinkURL(_ url: URL, in view: NSView) -> URL? {
        guard isMarker(url) else { return url }
        var bases: [String] = []
        var ancestor: NSView? = view
        while let current = ancestor {
            if let resolver = current as? PathLinkResolving {
                bases = resolver.pathLinkBaseDirectories
                break
            }
            ancestor = current.superview
        }
        return cache.resolve(url, baseDirectories: bases)
    }

    private static let cache = ResolutionCache()

    private final class ResolutionCache: @unchecked Sendable {
        private struct Entry {
            let resolved: URL?
            let at: Date
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]
        private let lifetime: TimeInterval = 3

        func resolve(_ marker: URL, baseDirectories: [String]) -> URL? {
            let key = baseDirectories.joined(separator: "\n") + "\0" + marker.absoluteString
            let now = Date()
            lock.lock()
            if let entry = entries[key], now.timeIntervalSince(entry.at) < lifetime {
                lock.unlock()
                return entry.resolved
            }
            lock.unlock()
            let resolved = PathLink.resolve(marker, baseDirectories: baseDirectories)
            lock.lock()
            if entries.count > 512 { entries.removeAll(keepingCapacity: true) }
            entries[key] = Entry(resolved: resolved, at: now)
            lock.unlock()
            return resolved
        }
    }
}

/// A view that knows which directories relative paths in its text are relative to.
protocol PathLinkResolving: AnyObject {
    var pathLinkBaseDirectories: [String] { get }
}
