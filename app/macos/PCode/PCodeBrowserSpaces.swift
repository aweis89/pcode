import AppKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// A tint for a space: its dot in the switcher and its wash behind the tab list.
enum PCodeBrowserSpaceColor: String, Codable, CaseIterable, Identifiable, Sendable {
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

/// A favourite: an icon in the grid above the tabs, shared by every space. It keeps its
/// saved address even while its live tab wanders off, and reopens there in its profile.
struct PCodeBrowserFavorite: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    /// Scrubbed with `PCodeBrowserHistory.key(for:)`, like every saved address.
    var url: String
    var profileID: UUID
    /// Only a name the user typed is saved; page titles never reach disk.
    var customTitle: String?

    var host: String { PCodeBrowserRegistry.siteFolder(url) ?? url }
    var title: String { customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? host }
}

/// A tab closed into the Archive, by hand or by auto-archive.
struct PCodeBrowserArchivedTab: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var url: String
    var profileID: UUID
    var spaceID: UUID?
    var customTitle: String?
    /// The page title while this process runs; stripped before saving.
    var pageTitle: String?
    var projectPath: String?
    var folder: String?
    var archivedAt: Date

    var displayTitle: String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        if let pageTitle, !pageTitle.isEmpty { return pageTitle }
        return PCodeBrowserRegistry.siteFolder(url) ?? url
    }

    func matches(_ query: String) -> Bool {
        let fields = [customTitle ?? "", pageTitle ?? "", url, folder ?? "", projectPath ?? ""]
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
    let projectPath: String?

    var title: String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        if let pageTitle, !pageTitle.isEmpty { return pageTitle }
        return URL(string: url)?.host ?? url
    }

    func matches(_ query: String) -> Bool {
        let fields = [title, url, folder ?? "", projectPath ?? ""]
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { term in
            fields.contains { $0.localizedCaseInsensitiveContains(String(term)) }
        }
    }
}

/// Arc-style space: its own pinned tabs, tabs and Archive. A space may browse as one
/// profile and may name a coding project, but needs neither.
struct PCodeBrowserSpace: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    /// An SF Symbol name, or a short emoji.
    var icon: String?
    var color: PCodeBrowserSpaceColor?
    /// New tabs in this space use this profile.
    var profileID: UUID?
    /// New tabs in this space are filed under this project.
    var projectPath: String?

    init(id: UUID = UUID(), name: String, icon: String? = nil, color: PCodeBrowserSpaceColor? = nil,
         profileID: UUID? = nil, projectPath: String? = nil) {
        self.id = id
        self.name = name
        self.icon = icon
        self.color = color
        self.profileID = profileID
        self.projectPath = projectPath
    }

    static func personal() -> PCodeBrowserSpace {
        PCodeBrowserSpace(name: "Personal", icon: "person.crop.circle", color: .blue)
    }

    var tint: Color { color?.color ?? .accentColor }

    /// Emoji render as text; anything else is treated as an SF Symbol name.
    var iconIsEmoji: Bool {
        guard let icon, let first = icon.unicodeScalars.first else { return false }
        return !first.isASCII && first.properties.isEmoji
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, icon, color, profileID, projectPath
    }

    /// Lenient: an unknown colour never loses the space.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? "Space"
        icon = (try? container.decodeIfPresent(String.self, forKey: .icon)) ?? nil
        color = ((try? container.decodeIfPresent(String.self, forKey: .color)) ?? nil)
            .flatMap(PCodeBrowserSpaceColor.init(rawValue:))
        profileID = (try? container.decodeIfPresent(UUID.self, forKey: .profileID)) ?? nil
        projectPath = (try? container.decodeIfPresent(String.self, forKey: .projectPath)) ?? nil
    }
}

/// Everything about spaces that outlives a restart, saved beside `browser-tabs.json` so
/// builds that predate spaces still read the tabs file.
struct PCodeBrowserSpacesState: Codable, Equatable {
    static let archiveCap = 200

    var spaces: [PCodeBrowserSpace] = [.personal()]
    var activeSpaceID: UUID?
    var favorites: [PCodeBrowserFavorite] = []
    /// Newest first, capped at `archiveCap`. Page titles are stripped before saving.
    var archive: [PCodeBrowserArchivedTab] = []

    init(spaces: [PCodeBrowserSpace] = [.personal()], activeSpaceID: UUID? = nil,
         favorites: [PCodeBrowserFavorite] = [], archive: [PCodeBrowserArchivedTab] = []) {
        self.spaces = spaces
        self.activeSpaceID = activeSpaceID
        self.favorites = favorites
        self.archive = archive
        normalize()
    }

    private enum CodingKeys: String, CodingKey {
        case spaces, activeSpaceID, favorites, archive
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
        normalize()
    }

    /// At least one space, unique ids, and an active space that exists.
    mutating func normalize() {
        var seen = Set<UUID>()
        spaces = spaces.filter { seen.insert($0.id).inserted }
        if spaces.isEmpty { spaces = [.personal()] }
        if activeSpaceID.map(seen.contains) != true { activeSpaceID = spaces[0].id }
        if archive.count > Self.archiveCap { archive.removeLast(archive.count - Self.archiveCap) }
    }

    /// What reaches disk: no page titles.
    var saved: PCodeBrowserSpacesState {
        var copy = self
        for index in copy.archive.indices { copy.archive[index].pageTitle = nil }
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

/// Site icons for the Browser sidebar. Fetched without cookies or credentials (an ephemeral
/// session with storage disabled, never any profile's website data), decoded off the main
/// thread, cached for the process, and replaced by a neutral fallback when unavailable.
@MainActor
final class PCodeBrowserFavicons: ObservableObject {
    static let shared = PCodeBrowserFavicons()
    nonisolated static let maxImageBytes = 1_048_576
    nonisolated static let maxDecodedPixelSize = 64
    private static let maxCachedOrigins = 256
    private static let transportRetryDelay: TimeInterval = 60

    @Published private(set) var images: [String: NSImage] = [:]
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
        session.dataTask(with: faviconURL) { [weak self] data, response, error in
            let httpStatus = (response as? HTTPURLResponse)?.statusCode
            let decoded: NSImage? = if error == nil, let data, let httpStatus, (200..<300).contains(httpStatus) {
                Self.decodeImage(from: data)
            } else {
                nil
            }
            let isTransientError = error != nil || (httpStatus.map { $0 >= 500 } ?? true)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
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
        }.resume()
    }

    private func store(_ image: NSImage, for key: String) {
        if images[key] == nil {
            order.append(key)
            if order.count > Self.maxCachedOrigins {
                let evicted = order.removeFirst()
                images.removeValue(forKey: evicted)
                settled.remove(evicted)
            }
        }
        images[key] = image
    }
}
