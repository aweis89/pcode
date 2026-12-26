import Foundation
import SwiftUI

/// A tint for a space: its dot in the switcher.
enum SpaceColor: String, Codable, CaseIterable, Identifiable, Sendable {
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

/// A set of projects with its own sessions, terminals and window layout.
struct Space: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    /// An SF Symbol name, or a short emoji.
    var icon: String?
    var color: SpaceColor?
    /// New terminals in this space use this profile, unless their project has its own.
    var profileID: UUID?
    var projectScope: ProjectScope

    init(id: UUID = UUID(), name: String, icon: String? = nil, color: SpaceColor? = nil,
         profileID: UUID? = nil, projectScope: ProjectScope = .all) {
        self.id = id
        self.name = name
        self.icon = icon
        self.color = color
        self.profileID = profileID
        self.projectScope = projectScope
    }

    @MainActor
    func includesProject(_ path: String) -> Bool {
        projectScope.includesProject(path) { ProfileStore.shared.profile(forProject: $0).id }
    }

    static func personal() -> Space {
        Space(name: "Personal", icon: "person.crop.circle", color: .blue)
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
            .flatMap(SpaceColor.init(rawValue:))
        profileID = (try? container.decodeIfPresent(UUID.self, forKey: .profileID)) ?? nil
        projectScope = (try? container.decode(ProjectScope.self, forKey: .projectScope)) ?? .all
    }
}

/// The user's spaces, saved on every change and shared by every window.
@MainActor
final class SpaceStore: ObservableObject {
    @Published private(set) var spaces: [Space] = [.personal()]
    @Published private var chosenSpaceID: UUID?

    var activeSpaceID: UUID { chosenSpaceID ?? spaces[0].id }
    var activeSpace: Space { spaces.first { $0.id == activeSpaceID } ?? spaces[0] }

    /// Named for the built-in browser that once shared it (`dev/webkit-browser.md`). Its
    /// favourites, bookmarks and archived tabs are still in there, and are written back as read.
    private let file: URL?
    private var others: [String: Any] = [:]

    nonisolated static let fileName = "browser-tabs-spaces.json"

    private nonisolated static var defaultFile: URL? {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return nil }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return support.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.pcode.terminal")
            .appendingPathComponent(fileName)
    }

    init(file: URL? = SpaceStore.defaultFile) {
        self.file = file
        guard let file, let data = try? Data(contentsOf: file),
              let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            // The next change would replace it, so keep a file that can't be read. Fails if there is none.
            if let file { try? FileManager.default.copyItem(at: file, to: file.appendingPathExtension("unreadable")) }
            return
        }
        others = saved
        // One malformed space never takes the rest with it.
        var seen = Set<UUID>()
        let loaded = (saved["spaces"] as? [Any] ?? []).compactMap { item -> Space? in
            guard let data = try? JSONSerialization.data(withJSONObject: item) else { return nil }
            return try? JSONDecoder().decode(Space.self, from: data)
        }.filter { seen.insert($0.id).inserted }
        if !loaded.isEmpty { spaces = loaded }
        let active = (saved["activeSpaceID"] as? String).flatMap(UUID.init(uuidString:))
        chosenSpaceID = active.flatMap { seen.contains($0) ? $0 : nil }
    }

    @discardableResult
    private func save() -> Bool {
        guard let file else { return true }
        do {
            others["spaces"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(spaces))
            others["activeSpaceID"] = activeSpaceID.uuidString
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: others).write(to: file, options: .atomic)
            return true
        } catch {
            NSLog("Could not save spaces: %@", error.localizedDescription)
            return false
        }
    }

    var holdsOldBrowser: Bool { !Set(others.keys).isSubset(of: ["spaces", "activeSpaceID"]) }

    /// Drops the old browser's favourites, bookmarks and archived tabs from the file. False
    /// if it couldn't be saved without them.
    func forgetOldBrowser() -> Bool {
        guard holdsOldBrowser else { return true }
        let before = others
        others = [:]
        guard save() else { others = before; return false }
        return true
    }

    func select(_ id: UUID) {
        guard id != chosenSpaceID, spaces.contains(where: { $0.id == id }) else { return }
        chosenSpaceID = id
        save()
    }

    /// Returns the new space, which becomes active.
    @discardableResult
    func add(name: String, icon: String? = nil, color: SpaceColor? = nil, profileID: UUID? = nil) -> Space {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let used = Set(spaces.compactMap(\.color))
        let space = Space(
            name: trimmed.isEmpty ? "Space \(spaces.count + 1)" : trimmed, icon: icon,
            color: color ?? SpaceColor.allCases.first { !used.contains($0) } ?? .gray,
            profileID: profileID)
        spaces.append(space)
        chosenSpaceID = space.id
        save()
        return space
    }

    func update(_ id: UUID, _ change: (inout Space) -> Void) {
        guard let index = spaces.firstIndex(where: { $0.id == id }) else { return }
        var space = spaces[index]
        change(&space)
        space.id = id
        let trimmed = space.name.trimmingCharacters(in: .whitespacesAndNewlines)
        space.name = trimmed.isEmpty ? spaces[index].name : trimmed
        guard space != spaces[index] else { return }
        spaces[index] = space
        save()
    }

    /// The neighbour a deleted space hands over to; none for the last one, which can't go.
    func heir(of id: UUID) -> Space? {
        guard spaces.count > 1, let index = spaces.firstIndex(where: { $0.id == id }) else { return nil }
        return spaces[index == 0 ? 1 : index - 1]
    }

    func delete(_ id: UUID) {
        guard let heir = heir(of: id) else { return }
        if activeSpaceID == id { chosenSpaceID = heir.id }
        spaces.removeAll { $0.id == id }
        save()
    }

    /// The neighbouring space for a swipe, wrapping at the ends.
    func adjacent(_ step: Int, from id: UUID? = nil) -> Space? {
        guard spaces.count > 1, let index = spaces.firstIndex(where: { $0.id == (id ?? activeSpaceID) }) else {
            return nil
        }
        return spaces[(index + step + spaces.count) % spaces.count]
    }
}
