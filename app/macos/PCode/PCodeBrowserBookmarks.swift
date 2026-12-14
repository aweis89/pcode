import Foundation

/// One bookmark read from another browser, before it becomes a pinned tab or favourite.
struct PCodeBrowserBookmark: Equatable, Sendable {
    var title: String
    var url: String
    /// Folder names from the source's root down, e.g. `["Bookmarks Bar", "Work"]`.
    var folderPath: [String] = []

    var folderName: String? { folderPath.isEmpty ? nil : folderPath.joined(separator: " / ") }
}

/// What one import produced: bookmarks (pinned tabs) and, from Arc, its favourites.
struct PCodeBrowserBookmarkImport: Equatable, Sendable {
    var bookmarks: [PCodeBrowserBookmark] = []
    var favorites: [PCodeBrowserBookmark] = []

    var isEmpty: Bool { bookmarks.isEmpty && favorites.isEmpty }
}

enum PCodeBrowserBookmarkError: Error, Equatable, LocalizedError, Sendable {
    case unreadable(String)
    case unrecognized(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let detail): return "The bookmarks file couldn't be read. \(detail)"
        case .unrecognized(let source): return "This doesn't look like a \(source) bookmarks file."
        }
    }
}

/// Browsers whose bookmarks Pcode can read straight from disk.
enum PCodeBrowserBookmarkBrowser: String, CaseIterable, Equatable, Sendable {
    case chrome, brave, edge, safari, arc

    var name: String {
        switch self {
        case .chrome: return "Chrome"
        case .brave: return "Brave"
        case .edge: return "Edge"
        case .safari: return "Safari"
        case .arc: return "Arc"
        }
    }

    /// Chromium browsers keep one `Bookmarks` file per profile directory under this folder.
    var chromiumRoot: String? {
        switch self {
        case .chrome: return "Library/Application Support/Google/Chrome"
        case .brave: return "Library/Application Support/BraveSoftware/Brave-Browser"
        case .edge: return "Library/Application Support/Microsoft Edge"
        case .safari, .arc: return nil
        }
    }
}

/// A bookmarks file on this Mac: a browser, and for Chromium browsers one of its profiles.
struct PCodeBrowserBookmarkLocation: Equatable, Sendable {
    let browser: PCodeBrowserBookmarkBrowser
    let file: URL
    /// The Chromium profile's name ("Person 1", "Work"); nil when the browser has one.
    var profileName: String? = nil

    var displayName: String {
        profileName.map { "\(browser.name) (\($0))" } ?? browser.name
    }

    /// Bookmarks files present under `home`. Safari's is listed whenever it exists, even
    /// though reading it needs Full Disk Access.
    static func detected(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                         fileManager: FileManager = .default) -> [PCodeBrowserBookmarkLocation] {
        var found: [PCodeBrowserBookmarkLocation] = []
        for browser in PCodeBrowserBookmarkBrowser.allCases {
            switch browser {
            case .chrome, .brave, .edge:
                guard let rootPath = browser.chromiumRoot else { continue }
                let root = home.appendingPathComponent(rootPath)
                let names = chromiumProfileNames(root: root)
                let dirs = ((try? fileManager.contentsOfDirectory(atPath: root.path)) ?? [])
                    .filter { $0 == "Default" || $0.hasPrefix("Profile ") }
                    .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                let profiles = dirs.compactMap { dir -> (String, URL)? in
                    let file = root.appendingPathComponent(dir).appendingPathComponent("Bookmarks")
                    return fileManager.fileExists(atPath: file.path) ? (dir, file) : nil
                }
                for (dir, file) in profiles {
                    found.append(PCodeBrowserBookmarkLocation(
                        browser: browser, file: file, profileName: profiles.count > 1 ? (names[dir] ?? dir) : nil))
                }
            case .safari:
                let file = home.appendingPathComponent("Library/Safari/Bookmarks.plist")
                // Without Full Disk Access even existence checks of ~/Library/Safari can fail;
                // the folder itself is still visible.
                if fileManager.fileExists(atPath: file.path)
                    || fileManager.fileExists(atPath: file.deletingLastPathComponent().path) {
                    found.append(PCodeBrowserBookmarkLocation(browser: .safari, file: file))
                }
            case .arc:
                let file = home.appendingPathComponent("Library/Application Support/Arc/StorableSidebar.json")
                if fileManager.fileExists(atPath: file.path) {
                    found.append(PCodeBrowserBookmarkLocation(browser: .arc, file: file))
                }
            }
        }
        return found
    }

    /// Profile directory → the name Chrome shows, from `Local State`.
    static func chromiumProfileNames(root: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("Local State")) else { return [:] }
        return PCodeBrowserBookmarkParser.chromiumProfileNames(localState: data)
    }
}

// MARK: - Parsers

/// Pure parsers for each browser's bookmarks format. Only http(s) links with a host are kept.
enum PCodeBrowserBookmarkParser {
    static let maxDepth = 64
    static let maxVisitedNodes = 50_000
    static let maxBookmarks = 25_000

    static func isWebURL(_ string: String) -> Bool {
        guard let url = URL(string: string),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return false }
        return true
    }

    private static func bookmark(title: String?, url: String?, path: [String]) -> PCodeBrowserBookmark? {
        guard let url = url?.trimmingCharacters(in: .whitespacesAndNewlines), isWebURL(url) else { return nil }
        let title = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return PCodeBrowserBookmark(title: title, url: url, folderPath: path)
    }

    // MARK: Chromium (Chrome, Brave, Edge)

    /// A Chromium `Bookmarks` JSON file: `roots.bookmark_bar`, `roots.other`, `roots.synced`.
    static func chromium(_ data: Data, source: String = "Chrome") throws -> [PCodeBrowserBookmark] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let roots = json["roots"] as? [String: Any] else { throw PCodeBrowserBookmarkError.unrecognized(source) }
        var result: [PCodeBrowserBookmark] = []
        var visitedNodes = 0
        func walk(_ node: [String: Any], path: [String], depth: Int) {
            guard depth < maxDepth, visitedNodes < maxVisitedNodes, result.count < maxBookmarks else { return }
            visitedNodes += 1
            if node["type"] as? String == "url" {
                if let mark = bookmark(title: node["name"] as? String, url: node["url"] as? String, path: path) {
                    result.append(mark)
                }
                return
            }
            let children = node["children"] as? [[String: Any]] ?? []
            let name = (node["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let childPath = name.isEmpty ? path : path + [name]
            for child in children { walk(child, path: childPath, depth: depth + 1) }
        }
        for key in ["bookmark_bar", "other", "synced"] {
            if let root = roots[key] as? [String: Any] { walk(root, path: [], depth: 0) }
        }
        return result
    }

    static func chromiumProfileNames(localState data: Data) -> [String: String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profile = json["profile"] as? [String: Any],
              let cache = profile["info_cache"] as? [String: Any] else { return [:] }
        var names: [String: String] = [:]
        for (dir, value) in cache {
            if let name = (value as? [String: Any])?["name"] as? String, !name.isEmpty { names[dir] = name }
        }
        return names
    }

    // MARK: Safari

    /// Safari's `Bookmarks.plist`. The Reading List and history proxies are skipped.
    static func safari(_ data: Data) throws -> [PCodeBrowserBookmark] {
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              root["Children"] != nil || root["WebBookmarkType"] != nil
        else { throw PCodeBrowserBookmarkError.unrecognized("Safari") }
        var result: [PCodeBrowserBookmark] = []
        var visitedNodes = 0
        func walk(_ node: [String: Any], path: [String], isRoot: Bool, depth: Int) {
            guard depth < maxDepth, visitedNodes < maxVisitedNodes, result.count < maxBookmarks else { return }
            visitedNodes += 1
            switch node["WebBookmarkType"] as? String {
            case "WebBookmarkTypeLeaf":
                let title = (node["URIDictionary"] as? [String: Any])?["title"] as? String
                if let mark = bookmark(title: title, url: node["URLString"] as? String, path: path) {
                    result.append(mark)
                }
            case "WebBookmarkTypeList", nil:
                let title = node["Title"] as? String ?? ""
                if title == "com.apple.ReadingList" { return }
                let name: String
                switch title {
                case "BookmarksBar": name = "Favourites Bar"
                case "BookmarksMenu": name = "Bookmarks Menu"
                default: name = title
                }
                let childPath = isRoot || name.isEmpty ? path : path + [name]
                for child in node["Children"] as? [[String: Any]] ?? [] {
                    walk(child, path: childPath, isRoot: false, depth: depth + 1)
                }
            default:
                return
            }
        }
        walk(root, path: [], isRoot: true, depth: 0)
        return result
    }

    // MARK: Arc

    /// Arc's `StorableSidebar.json`: its favourites (the top grid), and each space's pinned
    /// tabs filed under the space's name and their folders.
    static func arc(_ data: Data) throws -> PCodeBrowserBookmarkImport {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sidebar = json["sidebar"] as? [String: Any],
              let containers = sidebar["containers"] as? [[String: Any]]
        else { throw PCodeBrowserBookmarkError.unrecognized("Arc") }
        // Arc stores `items` and `spaces` as flat arrays alternating ids and objects.
        var items: [String: [String: Any]] = [:]
        var spaces: [[String: Any]] = []
        var favoriteContainers: [String] = []
        for container in containers {
            for case let item as [String: Any] in container["items"] as? [Any] ?? [] {
                if let id = item["id"] as? String { items[id] = item }
            }
            for case let space as [String: Any] in container["spaces"] as? [Any] ?? [] {
                spaces.append(space)
            }
            favoriteContainers += (container["topAppsContainerIDs"] as? [Any] ?? []).compactMap { $0 as? String }
        }
        guard !items.isEmpty || !spaces.isEmpty else { throw PCodeBrowserBookmarkError.unrecognized("Arc") }

        var visitedIDs: Set<String> = []
        var visitedNodes = 0
        func collect(_ id: String, path: [String], into result: inout [PCodeBrowserBookmark], depth: Int = 0) {
            guard depth < maxDepth, visitedNodes < maxVisitedNodes, result.count < maxBookmarks,
                  visitedIDs.insert(id).inserted,
                  let item = items[id]
            else { return }
            visitedNodes += 1
            let data = item["data"] as? [String: Any] ?? [:]
            if let tab = data["tab"] as? [String: Any] {
                let custom = (item["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                if let mark = bookmark(title: custom ?? tab["savedTitle"] as? String,
                                       url: tab["savedURL"] as? String, path: path) {
                    result.append(mark)
                }
                return
            }
            var childPath = path
            if data["list"] != nil, let title = item["title"] as? String, !title.isEmpty { childPath.append(title) }
            for child in (item["childrenIds"] as? [Any] ?? []).compactMap({ $0 as? String }) {
                collect(child, path: childPath, into: &result, depth: depth + 1)
            }
        }

        var result = PCodeBrowserBookmarkImport()
        for id in favoriteContainers { collect(id, path: [], into: &result.favorites) }
        for space in spaces {
            let ids = space["containerIDs"] as? [Any] ?? []
            // `["unpinned", id, "pinned", id]`: the id after "pinned" holds the pinned tabs.
            guard let marker = ids.firstIndex(where: { $0 as? String == "pinned" }),
                  marker + 1 < ids.count, let pinned = ids[marker + 1] as? String else { continue }
            let name = (space["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Space"
            collect(pinned, path: [name], into: &result.bookmarks)
        }
        return result
    }

    // MARK: Netscape bookmarks HTML

    /// The `NETSCAPE-Bookmark-file-1` HTML every browser exports: `<DT><H3>` names a folder
    /// whose `<DL>` follows, `<DT><A HREF>` is a bookmark. Tolerant of missing end tags.
    static func netscapeHTML(_ html: String) -> [PCodeBrowserBookmark] {
        // Strip HTML comments before tokenizing so commented-out <DL>/<A> tags can't corrupt the stack.
        let cleaned = html.replacingOccurrences(of: "<!--[\\s\\S]*?-->", with: "", options: .regularExpression)
        // Quote-aware attribute scan so `>` inside quoted ICON/HREF attributes never ends the tag early.
        let tagPattern = "<(/?)([A-Za-z0-9]+)((?:[^>\"']|\"[^\"]*\"|'[^']*')*)>"
        guard let regex = try? NSRegularExpression(pattern: tagPattern) else { return [] }
        let text = cleaned as NSString
        var result: [PCodeBrowserBookmark] = []
        // nil marks a list without a heading (the outermost one).
        var stack: [String?] = []
        var pendingFolder: String?
        var openTag: (name: String, attributes: String, textStart: Int)?
        for match in regex.matches(in: cleaned, range: NSRange(location: 0, length: text.length)) {
            if result.count >= maxBookmarks { break }
            let closing = text.substring(with: match.range(at: 1)) == "/"
            let name = text.substring(with: match.range(at: 2)).uppercased()
            let attributes = text.substring(with: match.range(at: 3))
            if closing, let open = openTag, open.name == name {
                let inner = text.substring(with: NSRange(location: open.textStart,
                                                         length: match.range.location - open.textStart))
                let label = decodeEntities(stripTags(inner)).trimmingCharacters(in: .whitespacesAndNewlines)
                if name == "H3" {
                    pendingFolder = label
                } else if name == "A" {
                    let path = stack.compactMap { $0 }
                    if let href = attribute("HREF", in: open.attributes).map(decodeEntities),
                       let mark = bookmark(title: label, url: href, path: path) {
                        result.append(mark)
                    }
                }
                openTag = nil
                continue
            }
            switch (closing, name) {
            case (false, "H3"), (false, "A"):
                openTag = (name, attributes, match.range.location + match.range.length)
            case (false, "DL"):
                stack.append(pendingFolder.flatMap { $0.isEmpty ? nil : $0 })
                pendingFolder = nil
            case (true, "DL"):
                if !stack.isEmpty { stack.removeLast() }
                pendingFolder = nil
            default:
                break
            }
        }
        return result
    }

    static func attribute(_ name: String, in attributes: String) -> String? {
        let pattern = "(?i)(?:^|\\s)\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: attributes, range: NSRange(attributes.startIndex..., in: attributes))
        else { return nil }
        for group in 1...3 {
            if let range = Range(match.range(at: group), in: attributes) { return String(attributes[range]) }
        }
        return nil
    }

    private static func stripTags(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
    }

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}"]
        var output = ""
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            if char == "&", let semi = text[index...].prefix(12).firstIndex(of: ";") {
                let entity = String(text[text.index(after: index)..<semi])
                var decoded: String?
                if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                    decoded = UInt32(entity.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String($0) }
                } else if entity.hasPrefix("#") {
                    decoded = UInt32(entity.dropFirst()).flatMap(Unicode.Scalar.init).map { String($0) }
                } else {
                    decoded = named[entity.lowercased()]
                }
                if let decoded {
                    output += decoded
                    index = text.index(after: semi)
                    continue
                }
            }
            output.append(char)
            index = text.index(after: index)
        }
        return output
    }
}

// MARK: - Export

/// Writes bookmarks as Netscape bookmarks HTML, the format every browser imports.
enum PCodeBrowserBookmarkExporter {
    /// `bookmarks` in order; consecutive bookmarks sharing a folder path nest under one `<H3>`.
    static func html(_ bookmarks: [PCodeBrowserBookmark], title: String = "Bookmarks") -> String {
        final class Folder {
            let name: String
            var children: [Child] = []
            init(name: String) { self.name = name }
        }
        enum Child {
            case bookmark(PCodeBrowserBookmark)
            case folder(Folder)
        }
        let root = Folder(name: "")
        for bookmark in bookmarks {
            var folder = root
            for name in bookmark.folderPath {
                if let existing = folder.children.lazy.compactMap({ child -> Folder? in
                    if case .folder(let sub) = child, sub.name == name { return sub }
                    return nil
                }).first {
                    folder = existing
                } else {
                    let sub = Folder(name: name)
                    folder.children.append(.folder(sub))
                    folder = sub
                }
            }
            folder.children.append(.bookmark(bookmark))
        }
        var lines = [
            "<!DOCTYPE NETSCAPE-Bookmark-file-1>",
            "<!-- This is an automatically generated file.",
            "     It will be read and overwritten.",
            "     DO NOT EDIT! -->",
            "<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">",
            "<TITLE>\(escape(title))</TITLE>",
            "<H1>\(escape(title))</H1>",
        ]
        func write(_ folder: Folder, indent: String) {
            lines.append("\(indent)<DL><p>")
            for child in folder.children {
                switch child {
                case .bookmark(let mark):
                    let label = mark.title.isEmpty ? mark.url : mark.title
                    lines.append("\(indent)    <DT><A HREF=\"\(escape(mark.url))\">\(escape(label))</A>")
                case .folder(let sub):
                    lines.append("\(indent)    <DT><H3>\(escape(sub.name))</H3>")
                    write(sub, indent: indent + "    ")
                }
            }
            lines.append("\(indent)</DL><p>")
        }
        write(root, indent: "")
        return lines.joined(separator: "\n") + "\n"
    }

    static func escape(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.count)
        for char in text {
            switch char {
            case "&": output += "&amp;"
            case "<": output += "&lt;"
            case ">": output += "&gt;"
            case "\"": output += "&quot;"
            case "'": output += "&#39;"
            default: output.append(char)
            }
        }
        return output
    }
}

// MARK: - Mapping into spaces

/// Decides which imported bookmarks are new: a URL already pinned, already a favourite, or
/// listed earlier in the same import is skipped. URLs compare by their saved form
/// (`PCodeBrowserHistory.key`, as `PCodeBrowserRegistry.safeURL` saves them), so fragments
/// and token parameters don't make duplicates.
enum PCodeBrowserBookmarkDedupe {
    /// The form a pinned tab or favourite saves `string` in, or nil for a URL without a host.
    static func key(_ string: String) -> String? {
        guard let url = URL(string: string), let host = url.host, !host.isEmpty else { return nil }
        return PCodeBrowserHistory.key(for: url)
    }

    struct Result: Equatable {
        var bookmarks: [PCodeBrowserBookmark] = []
        var favorites: [PCodeBrowserBookmark] = []
        var duplicates = 0
    }

    static func newItems(_ imported: PCodeBrowserBookmarkImport, existingPinned: Set<String>,
                         existingFavorites: Set<String>) -> Result {
        var result = Result()
        var seenFavorites = existingFavorites
        var seenPinned = existingPinned.union(existingFavorites)
        for var mark in imported.favorites {
            guard let key = key(mark.url) else { continue }
            guard seenFavorites.insert(key).inserted else {
                result.duplicates += 1
                continue
            }
            seenPinned.insert(key)
            mark.url = key
            result.favorites.append(mark)
        }
        for var mark in imported.bookmarks {
            guard let key = key(mark.url) else { continue }
            guard seenPinned.insert(key).inserted else {
                result.duplicates += 1
                continue
            }
            mark.url = key
            result.bookmarks.append(mark)
        }
        return result
    }
}
