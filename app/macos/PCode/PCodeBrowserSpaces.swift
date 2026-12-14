import AppKit
import Foundation
import SwiftUI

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
struct PCodeBrowserSpace: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    /// An SF Symbol name, or a short emoji.
    var icon: String?
    var color: PCodeBrowserSpaceColor?
    /// New tabs in this space use this profile.
    var profileID: UUID?

    init(id: UUID = UUID(), name: String, icon: String? = nil, color: PCodeBrowserSpaceColor? = nil,
         profileID: UUID? = nil) {
        self.id = id
        self.name = name
        self.icon = icon
        self.color = color
        self.profileID = profileID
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
        case id, name, icon, color, profileID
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
    }
}

/// Everything about spaces that outlives a restart, saved beside `browser-tabs.json` so
/// builds that predate spaces still read the tabs file.
struct PCodeBrowserSpacesState: Codable, Equatable {
    static let archiveCap = 200

    var spaces: [PCodeBrowserSpace] = [.personal()]
    var activeSpaceID: UUID?
    var favorites: [PCodeBrowserFavorite] = []
    /// Newest first, capped at `archiveCap`. Page titles are sanitized before saving.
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

    /// At least one space, unique ids, an active space that exists, and sanitized archive titles.
    mutating func normalize() {
        var seen = Set<UUID>()
        spaces = spaces.filter { seen.insert($0.id).inserted }
        if spaces.isEmpty { spaces = [.personal()] }
        if activeSpaceID.map(seen.contains) != true { activeSpaceID = spaces[0].id }
        if archive.count > Self.archiveCap { archive.removeLast(archive.count - Self.archiveCap) }
        for index in archive.indices {
            archive[index].pageTitle = PCodeBrowserArchivedTab.sanitizedTitle(archive[index].pageTitle)
        }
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

/// Site icons for the Favourites grid. Fetched without cookies (an ephemeral session, not
/// any profile's website data), cached for the process, and replaced by a letter on failure.
@MainActor
final class PCodeBrowserFavicons: ObservableObject {
    static let shared = PCodeBrowserFavicons()

    @Published private(set) var images: [String: NSImage] = [:]
    private var requested = Set<String>()
    private let session = URLSession(configuration: .ephemeral)

    func image(for host: String) -> NSImage? {
        if !requested.contains(host) { load(host) }
        return images[host]
    }

    private func load(_ host: String) {
        requested.insert(host)
        guard !host.isEmpty, let url = URL(string: "https://\(host)/favicon.ico") else { return }
        session.dataTask(with: url) { data, response, _ in
            guard let data, (response as? HTTPURLResponse)?.statusCode == 200 else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let image = NSImage(data: data), image.isValid else { return }
                    PCodeBrowserFavicons.shared.images[host] = image
                }
            }
        }.resume()
    }
}
