import AppKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// A tint for a space: its dot in the switcher and its wash behind the tab list.
enum PCodeSpaceColor: String, Codable, CaseIterable, Identifiable, Sendable {
    case blue, purple, pink, red, orange, yellow, green, teal, gray

    var id: String { rawValue }
    var label: String { rawValue.capitalized }

    var color: Color {
        switch self {
        case .blue: return .blue
        case .purple: return .purple
        case .pink: return .pink
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .teal: return .teal
        case .gray: return .gray
        }
    }
}

/// A favourite: an icon in the grid above the tabs. It belongs to the space it was added in
/// unless shared with every space. It keeps its saved address even while its live tab
/// wanders off, and reopens there in its profile.
struct PCodeBrowserFavorite: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    /// Scrubbed with `PCodeBrowserHistory.key(for:)`, like every saved address.
    var url: String
    var profileID: UUID
    /// Only a name the user typed is saved; page titles never reach disk.
    var customTitle: String?
    /// The one space that shows it; `nil` shares it with every space (and is what
    /// favourites saved before per-space favourites decode to).
    var spaceID: UUID?

    var isShared: Bool { spaceID == nil }

    /// Whether the grid shows it while `space` is active.
    func isVisible(in space: UUID) -> Bool { spaceID == nil || spaceID == space }

    var host: String { PCodeBrowserRegistry.siteFolder(url) ?? url }
    var title: String { customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? host }
}

/// Saved independently of tabs and spaces. A nil project shares the bookmark across projects.
struct PCodeBrowserLibraryBookmark: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    var url: String
    var title: String
    var profileID: UUID
    var projectPath: String?
    var folder: String?
    var tags: [String]

    var sanitized: Self? {
        guard let address = PCodeBrowserRegistry.safeURL(url) else { return nil }
        var result = self
        result.url = address
        // A page without a title may have the original, unsanitized address as its title.
        let label = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // A copied pin may already have a scrubbed address but still show the raw URL.
        let safeLabel = PCodeBrowserRegistry.safeURL(label) ?? label
        result.title = PCodeBrowserArchivedTab.sanitizedTitle(safeLabel)
            ?? PCodeBrowserRegistry.siteFolder(address) ?? address
        result.folder = PCodeBrowserArchivedTab.sanitizedTitle(folder)
        var seen = Set<String>()
        result.tags = tags.compactMap { PCodeBrowserArchivedTab.sanitizedTitle($0) }
            .filter { seen.insert($0.lowercased()).inserted }
        return result
    }
}

/// A tab closed into the Archive, by hand or by auto-archive.
struct PCodeBrowserArchivedTab: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var url: String
    var profileID: UUID
    var spaceID: UUID?
    var customTitle: String?
    /// The page title, sanitized (control characters stripped, length capped) before saving.
    var pageTitle: String?
    var folder: String?
    var archivedAt: Date

    static let maxTitleLength = 200

    /// Sanitizes a page title for persistence: replaces line breaks and tabs with single spaces,
    /// strips control characters, trims whitespace, and truncates to `maxTitleLength` characters.
    static func sanitizedTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var scalars = String.UnicodeScalarView()
        var lastWasSpace = true
        for scalar in raw.unicodeScalars {
            if CharacterSet.newlines.contains(scalar) || scalar == "\t" || scalar == " " {
                if !lastWasSpace {
                    scalars.append(" ")
                    lastWasSpace = true
                }
            } else if CharacterSet.controlCharacters.contains(scalar) {
                continue
            } else {
                scalars.append(scalar)
                lastWasSpace = false
            }
        }
        var cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count > maxTitleLength {
            cleaned = String(cleaned.prefix(maxTitleLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cleaned.isEmpty ? nil : cleaned
    }

    var displayTitle: String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        if let pageTitle, !pageTitle.isEmpty { return pageTitle }
        return PCodeBrowserRegistry.siteFolder(url) ?? url
    }

    func matches(_ query: String) -> Bool {
        let fields = [customTitle ?? "", pageTitle ?? "", url, folder ?? ""]
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { term in
            fields.contains { $0.localizedCaseInsensitiveContains(String(term)) }
        }
    }
}

/// A pinned tab whose page is closed. It keeps its place in the pinned section and
/// reopens its saved address when clicked.
struct PCodeBrowserDormantTab: Identifiable, Equatable {
    let id: UUID
    let url: String
    let profileID: UUID
    let spaceID: UUID?
    let customTitle: String?
    /// Known only if the tab closed in this process.
    let pageTitle: String?
    let folder: String?
    let order: Int

    var title: String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        if let pageTitle, !pageTitle.isEmpty { return pageTitle }
        return URL(string: url)?.host ?? url
    }

    func matches(_ query: String) -> Bool {
        let fields = [title, url, folder ?? ""]
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { term in
            fields.contains { $0.localizedCaseInsensitiveContains(String(term)) }
        }
    }
}

/// Arc-style space: its own pinned tabs, tabs and Archive. A space may browse as one
/// profile, but needs none.
struct PCodeSpace: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    /// An SF Symbol name, or a short emoji.
    var icon: String?
    var color: PCodeSpaceColor?
    /// New tabs in this space use this profile.
    var profileID: UUID?
    var projectScope: PCodeProjectScope

    init(id: UUID = UUID(), name: String, icon: String? = nil, color: PCodeSpaceColor? = nil,
         profileID: UUID? = nil, projectScope: PCodeProjectScope = .all) {
        self.id = id
        self.name = name
        self.icon = icon
        self.color = color
        self.profileID = profileID
        self.projectScope = projectScope
    }

    @MainActor
    func includesProject(_ path: String) -> Bool {
        projectScope.includesProject(path) { PCodeProfileStore.shared.profile(forProject: $0).id }
    }

    static func personal() -> PCodeSpace {
        PCodeSpace(name: "Personal", icon: "person.crop.circle", color: .blue)
    }

    var tint: Color { color?.color ?? .accentColor }

    /// Emoji render as text; anything else is treated as an SF Symbol name.
    var iconIsEmoji: Bool {
        guard let icon, let first = icon.unicodeScalars.first else { return false }
        return !first.isASCII && first.properties.isEmoji
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, icon, color, profileID, projectScope
    }

    /// Lenient: an unknown colour never loses the space.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? "Space"
        icon = (try? container.decodeIfPresent(String.self, forKey: .icon)) ?? nil
        color = ((try? container.decodeIfPresent(String.self, forKey: .color)) ?? nil)
            .flatMap(PCodeSpaceColor.init(rawValue:))
        profileID = (try? container.decodeIfPresent(UUID.self, forKey: .profileID)) ?? nil
        projectScope = (try? container.decode(PCodeProjectScope.self, forKey: .projectScope)) ?? .all
    }
}

/// Everything about spaces that outlives a restart, saved beside `browser-tabs.json` so
/// builds that predate spaces still read the tabs file.
struct PCodeBrowserSpacesState: Codable, Equatable {
    static let archiveCap = 200

    var spaces: [PCodeSpace] = [.personal()]
    var activeSpaceID: UUID?
    var favorites: [PCodeBrowserFavorite] = []
    var libraryBookmarks: [PCodeBrowserLibraryBookmark] = []
    /// Newest first, capped at `archiveCap`. Page titles are sanitized before saving.
    var archive: [PCodeBrowserArchivedTab] = []

    init(spaces: [PCodeSpace] = [.personal()], activeSpaceID: UUID? = nil,
         favorites: [PCodeBrowserFavorite] = [], archive: [PCodeBrowserArchivedTab] = [],
         libraryBookmarks: [PCodeBrowserLibraryBookmark] = []) {
        self.spaces = spaces
        self.activeSpaceID = activeSpaceID
        self.favorites = favorites
        self.archive = archive
        self.libraryBookmarks = libraryBookmarks.compactMap(\.sanitized)
        normalize()
    }

    private enum CodingKeys: String, CodingKey {
        case spaces, activeSpaceID, favorites, archive, libraryBookmarks
    }

    /// One malformed space, favourite or archived tab never takes the rest with it.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func lossy<T: Decodable>(_ key: CodingKeys) -> [T] {
            ((try? container.decodeIfPresent([Lossy<T>].self, forKey: key)) ?? nil)?.compactMap(\.value) ?? []
        }
        spaces = lossy(.spaces)
        activeSpaceID = (try? container.decodeIfPresent(UUID.self, forKey: .activeSpaceID)) ?? nil
        favorites = lossy(.favorites)
        archive = lossy(.archive)
        let bookmarks: [PCodeBrowserLibraryBookmark] = lossy(.libraryBookmarks)
        var seen = Set<UUID>()
        libraryBookmarks = bookmarks.compactMap(\.sanitized).filter { seen.insert($0.id).inserted }
        normalize()
    }

    mutating func addProject(_ path: String, to destination: UUID) {
        guard let index = spaces.firstIndex(where: { $0.id == destination }) else { return }
        spaces[index].projectScope.add(path)
    }

    mutating func removeProject(_ path: String, from source: UUID) {
        guard let index = spaces.firstIndex(where: { $0.id == source }) else { return }
        spaces[index].projectScope.remove(path)
    }

    mutating func moveProject(_ path: String, from source: UUID, to destination: UUID) {
        guard source != destination,
              let from = spaces.firstIndex(where: { $0.id == source }),
              let to = spaces.firstIndex(where: { $0.id == destination }) else { return }
        spaces[to].projectScope.add(path)
        spaces[from].projectScope.remove(path)
    }

    /// At least one space, unique ids, an active space that exists, favourites that belong to a
    /// space that exists (else shared, so none vanish), and sanitized archive titles.
    mutating func normalize() {
        var seen = Set<UUID>()
        spaces = spaces.filter { seen.insert($0.id).inserted }
        if spaces.isEmpty { spaces = [.personal()] }
        if activeSpaceID.map(seen.contains) != true { activeSpaceID = spaces[0].id }
        for index in favorites.indices where favorites[index].spaceID.map(seen.contains) == false {
            favorites[index].spaceID = nil
        }
        if archive.count > Self.archiveCap { archive.removeLast(archive.count - Self.archiveCap) }
        for index in archive.indices {
            archive[index].pageTitle = PCodeBrowserArchivedTab.sanitizedTitle(archive[index].pageTitle)
        }
    }

    /// Drops favourite `id` onto `target` in the grid: it lands just after `target` when dragged
    /// forward and just before it when dragged back, so every slot is reachable. Favourites other
    /// spaces show stay where they are in the shared list.
    mutating func moveFavorite(_ id: UUID, onto target: UUID) {
        guard id != target, let from = favorites.firstIndex(where: { $0.id == id }),
              let to = favorites.firstIndex(where: { $0.id == target }) else { return }
        let moving = favorites.remove(at: from)
        let landing = favorites.firstIndex { $0.id == target } ?? to
        favorites.insert(moving, at: from < to ? landing + 1 : landing)
    }

    /// What reaches disk: archive page titles are sanitized (control chars stripped, capped at
    /// `PCodeBrowserArchivedTab.maxTitleLength`). Archive entries stay UI-only and are never
    /// sent to agents or logs.
    var saved: PCodeBrowserSpacesState {
        var copy = self
        for index in copy.archive.indices {
            copy.archive[index].pageTitle = PCodeBrowserArchivedTab.sanitizedTitle(copy.archive[index].pageTitle)
        }
        return copy
    }

    private struct Lossy<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }
}

/// How long an unpinned tab may sit untouched before it's closed into the Archive.
enum PCodeBrowserAutoArchive: String, Codable, CaseIterable, Identifiable, Sendable {
    case twelveHours, day, week, month, never

    var id: String { rawValue }

    var label: String {
        switch self {
        case .twelveHours: return "After 12 Hours"
        case .day: return "After 24 Hours"
        case .week: return "After 7 Days"
        case .month: return "After 30 Days"
        case .never: return "Never"
        }
    }

    var interval: TimeInterval? {
        switch self {
        case .twelveHours: return 12 * 3600
        case .day: return 24 * 3600
        case .week: return 7 * 24 * 3600
        case .month: return 30 * 24 * 3600
        case .never: return nil
        }
    }
}

/// When idle Browser tabs give back their memory. An unloaded tab keeps its place and
/// address and reloads when you go back to it.
enum PCodeBrowserAutoUnload: String, Codable, CaseIterable, Identifiable, Sendable {
    case thirtyMinutes, hour, fourHours, never

    var id: String { rawValue }

    var label: String {
        switch self {
        case .thirtyMinutes: return "After 30 Minutes"
        case .hour: return "After 1 Hour"
        case .fourHours: return "After 4 Hours"
        case .never: return "Never"
        }
    }

    var interval: TimeInterval? {
        switch self {
        case .thirtyMinutes: return 30 * 60
        case .hour: return 3600
        case .fourHours: return 4 * 3600
        case .never: return nil
        }
    }
}

/// Site icons for the Browser sidebar. Fetched without cookies or credentials (an ephemeral
/// session with storage disabled, never any profile's website data), decoded off the main
/// thread, cached for the process, and replaced by a neutral fallback when unavailable.
///
/// Many sites (gemini.google.com, chatgpt.com) 404 on `/favicon.ico` and declare their icon
/// only in `<link rel="icon">`, so the home page's link tags are tried first and
/// `/favicon.ico` is the last resort.
@MainActor
final class PCodeBrowserFavicons: ObservableObject {
    static let shared = PCodeBrowserFavicons()
    nonisolated static let maxImageBytes = 1_048_576
    nonisolated static let maxDecodedPixelSize = 64
    private static let maxCachedOrigins = 256
    private static let transportRetryDelay: TimeInterval = 60

    @Published private(set) var images: [String: NSImage] = [:]
    /// Origins whose icon is dark enough to vanish on a dark background (GitHub's black Octocat).
    @Published private(set) var darkIcons = Set<String>()
    private var order: [String] = []
    private var settled = Set<String>()
    private var inFlight = Set<String>()
    private var retryAfter: [String: Date] = [:]
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config)
    }()

    /// Origin key (`scheme://host[:port]`) for an `http` or `https` URL, with default ports removed.
    nonisolated static func cacheKey(for urlString: String) -> String? {
        originComponents(for: urlString)?.url?.absoluteString
    }

    /// `/favicon.ico` URL on the site's origin, for `http` and `https` URLs only.
    nonisolated static func faviconURL(for urlString: String) -> URL? {
        guard var components = originComponents(for: urlString) else { return nil }
        components.path = "/favicon.ico"
        return components.url
    }

    /// Single uppercase letter/digit from a web site's host (ignoring `www.`), or `nil` for non-web/blank URLs.
    nonisolated static func fallbackLetter(for urlString: String) -> String? {
        guard originComponents(for: urlString) != nil,
              let host = PCodeBrowserRegistry.siteFolder(urlString),
              let first = host.first, first.isLetter || first.isNumber else { return nil }
        return String(first).uppercased()
    }

    /// Decodes a raster favicon off the main thread, rejecting PDFs/non-images and capping pixels.
    nonisolated static func decodeImage(from data: Data) -> NSImage? {
        guard !data.isEmpty, data.count <= maxImageBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let typeID = CGImageSourceGetType(source) as String?,
              let utType = UTType(typeID),
              utType.conforms(to: .image),
              !utType.conforms(to: .pdf) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDecodedPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              cgImage.width > 0, cgImage.height > 0 else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    /// Whether an icon's visible pixels are dark enough to need a light backing in dark mode:
    /// alpha-weighted mean luminance below `threshold`, ignoring nearly transparent pixels.
    /// A fully opaque dark square is not flagged (its own edge stays visible), only icons whose
    /// shape is carried by dark ink on transparency.
    nonisolated static func isDarkIcon(_ image: CGImage, threshold: Double = 0.22) -> Bool {
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return false }
        var luminance = 0.0, weight = 0.0, transparent = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[index + 3]) / 255
            if alpha < 0.1 { transparent += 1; continue }
            // Premultiplied: un-premultiply before weighting by alpha again.
            let red = Double(pixels[index]) / 255 / alpha
            let green = Double(pixels[index + 1]) / 255 / alpha
            let blue = Double(pixels[index + 2]) / 255 / alpha
            luminance += (0.2126 * red + 0.7152 * green + 0.0722 * blue) * alpha
            weight += alpha
        }
        // An opaque tile shows its own outline; only transparent-backed ink disappears.
        guard weight > 0, transparent >= side * side / 8 else { return false }
        return luminance / weight < threshold
    }

    /// Pure lookup: whether the cached icon for this URL needs a light platter on dark backgrounds.
    func needsLightBacking(forURL urlString: String) -> Bool {
        guard let key = Self.cacheKey(for: urlString) else { return false }
        return darkIcons.contains(key)
    }

    private nonisolated static func originComponents(for urlString: String) -> URLComponents? {
        guard var components = URLComponents(string: urlString),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.percentEncodedHost?.lowercased(),
              !host.isEmpty else { return nil }
        components.scheme = scheme
        components.percentEncodedHost = host
        if (scheme == "http" && components.port == 80) || (scheme == "https" && components.port == 443) {
            components.port = nil
        }
        components.user = nil
        components.password = nil
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components
    }

    /// Pure cache lookup safe to call inside `View.body`.
    func cachedImage(forURL urlString: String) -> NSImage? {
        guard let key = Self.cacheKey(for: urlString) else { return nil }
        return images[key]
    }

    /// Triggers an ephemeral fetch if this origin isn't cached, settled, or backing off from a transport error.
    func loadIfNeeded(forURL urlString: String) {
        guard let key = Self.cacheKey(for: urlString),
              !settled.contains(key),
              !inFlight.contains(key),
              let faviconURL = Self.faviconURL(for: urlString) else { return }
        if let retry = retryAfter[key], Date() < retry { return }
        retryAfter.removeValue(forKey: key)
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        inFlight.insert(key)
        let session = session
        Task { [weak self] in
            let (decoded, isTransientError) = await Self.fetchIcon(favicon: faviconURL, session: session)
            guard let self else { return }
            self.inFlight.remove(key)
            if let decoded {
                self.store(decoded, for: key)
                self.settled.insert(key)
            } else if isTransientError {
                self.retryAfter[key] = Date().addingTimeInterval(Self.transportRetryDelay)
            } else {
                self.settled.insert(key)
            }
        }
    }

    /// Tries the home page's declared icons (at most five), then `/favicon.ico`. Transient only
    /// when nothing decoded and some request hit a transport error or a 5xx.
    private nonisolated static func fetchIcon(
        favicon: URL, session: URLSession
    ) async -> (image: NSImage?, transient: Bool) {
        var transient = false
        func get(_ url: URL) async -> (Data, URL)? {
            guard let (data, response) = try? await session.data(from: url) else {
                transient = true
                return nil
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status >= 500 { transient = true }
            guard (200..<300).contains(status) else { return nil }
            return (data, response.url ?? url)
        }
        var candidates: [URL] = []
        if let home = URL(string: "/", relativeTo: favicon)?.absoluteURL,
           let (data, finalURL) = await get(home) {
            let head = data.prefix(512 * 1024)
            if let html = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) {
                candidates = Array(iconURLs(in: html, base: finalURL).prefix(5))
            }
        }
        if !candidates.contains(favicon) { candidates.append(favicon) }
        for url in candidates {
            if let (data, _) = await get(url), let image = decodeImage(from: data) {
                return (image, false)
            }
        }
        return (nil, transient)
    }

    /// Icon URLs declared by `<link rel="…icon…">` tags, best first: sized raster icons
    /// nearest 32px (but not below 16px), then unsized ones, apple-touch icons, and SVG last.
    /// `mask-icon` and `fluid-icon` are skipped (monochrome or not favicons), as are non-https
    /// and `data:` URLs.
    nonisolated static func iconURLs(in html: String, base: URL) -> [URL] {
        struct Candidate { let url: URL; let rank: Int; let order: Int }
        let range = NSRange(html.startIndex..., in: html)
        guard let linkTag = try? NSRegularExpression(pattern: "<link\\b[^>]*>", options: .caseInsensitive)
        else { return [] }
        var found: [Candidate] = []
        for (order, match) in linkTag.matches(in: html, range: range).enumerated() {
            guard let tagRange = Range(match.range, in: html) else { continue }
            let tag = String(html[tagRange])
            guard let rel = attribute("rel", in: tag)?.lowercased(),
                  let href = attribute("href", in: tag), !href.isEmpty,
                  let url = URL(string: href.replacingOccurrences(of: "&amp;", with: "&"), relativeTo: base)?
                    .absoluteURL,
                  url.scheme == "https" else { continue }
            let rels = Set(rel.split(separator: " ").map(String.init))
            let isTouch = rels.contains("apple-touch-icon") || rels.contains("apple-touch-icon-precomposed")
            guard rels.contains("icon") || isTouch else { continue }
            let type = attribute("type", in: tag)?.lowercased() ?? ""
            let isSVG = type.contains("svg") || url.path.lowercased().hasSuffix(".svg")
            let size = attribute("sizes", in: tag)
                .flatMap { $0.lowercased().split(separator: "x").first.flatMap { Int($0) } }
            let rank: Int
            if isSVG { rank = 3000 }
            else if isTouch { rank = 2000 }
            else if let size { rank = size < 16 ? 1500 : abs(size - 32) }
            else { rank = 1000 }
            found.append(Candidate(url: url, rank: rank, order: order))
        }
        var seen = Set<URL>()
        return found.sorted { ($0.rank, $0.order) < ($1.rank, $1.order) }
            .map(\.url)
            .filter { seen.insert($0).inserted }
    }

    private nonisolated static func attribute(_ name: String, in tag: String) -> String? {
        // Not `\b`: that would also match `data-href=`.
        let pattern = "(?<![\\w-])\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag))
        else { return nil }
        for group in 1...3 {
            if let range = Range(match.range(at: group), in: tag) { return String(tag[range]) }
        }
        return nil
    }

    private func store(_ image: NSImage, for key: String) {
        if images[key] == nil {
            order.append(key)
            if order.count > Self.maxCachedOrigins {
                let evicted = order.removeFirst()
                images.removeValue(forKey: evicted)
                darkIcons.remove(evicted)
                settled.remove(evicted)
            }
        }
        images[key] = image
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
           Self.isDarkIcon(cgImage) {
            darkIcons.insert(key)
        } else {
            darkIcons.remove(key)
        }
    }
}
