import Foundation

/// A visibility filter, independent of the profile used for new browser tabs.
/// Callers supply project roots (e.g. a session's project, not its worktree).
struct PCodeProjectScope: Codable, Equatable, Sendable {
    static let all = Self(includesAll: true)

    static func explicit(_ paths: Set<String>) -> Self {
        Self(paths: paths)
    }

    var includesAll: Bool
    private(set) var paths: Set<String>
    private(set) var excludedPaths: Set<String>
    var profileIDs: Set<UUID>
    var directories: Set<String> {
        didSet { directories = Self.normalized(directories) }
    }

    init(includesAll: Bool = false, paths: Set<String> = [], excludedPaths: Set<String> = [],
         profileIDs: Set<UUID> = [], directories: Set<String> = []) {
        self.includesAll = includesAll
        self.excludedPaths = Self.normalized(excludedPaths)
        self.paths = Self.normalized(paths).subtracting(self.excludedPaths)
        self.profileIDs = profileIDs
        self.directories = Self.normalized(directories)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            includesAll: try container.decode(Bool.self, forKey: .includesAll),
            paths: try container.decodeIfPresent(Set<String>.self, forKey: .paths) ?? [],
            excludedPaths: try container.decodeIfPresent(Set<String>.self, forKey: .excludedPaths) ?? [],
            profileIDs: try container.decodeIfPresent(Set<UUID>.self, forKey: .profileIDs) ?? [],
            directories: try container.decodeIfPresent(Set<String>.self, forKey: .directories) ?? []
        )
    }

    private static func normalized(_ paths: Set<String>) -> Set<String> {
        Set(paths.lazy.filter { !$0.isEmpty }.map(PCodeProfilesConfig.normalizedPath))
    }

    mutating func add(_ path: String) {
        guard !path.isEmpty else { return }
        let root = PCodeProfilesConfig.normalizedPath(path)
        excludedPaths.remove(root)
        if !includesAll { paths.insert(root) }
    }

    mutating func remove(_ path: String) {
        guard !path.isEmpty else { return }
        let root = PCodeProfilesConfig.normalizedPath(path)
        paths.remove(root)
        // Otherwise a rule could immediately add this project back.
        if includesAll || !profileIDs.isEmpty || !directories.isEmpty { excludedPaths.insert(root) }
    }

    func includesProject(_ path: String, profileID: (String) -> UUID?) -> Bool {
        if includesAll && excludedPaths.isEmpty { return true }
        guard !path.isEmpty else { return includesAll }
        let root = PCodeProfilesConfig.normalizedPath(path)
        if excludedPaths.contains(root) { return false }
        if includesAll || paths.contains(root) { return true }
        if directories.contains(where: { $0 == "/" || root == $0 || root.hasPrefix($0 + "/") }) { return true }
        guard !profileIDs.isEmpty, let id = profileID(root) else { return false }
        return profileIDs.contains(id)
    }
}
