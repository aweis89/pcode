import Foundation

/// How the app spells folder paths, so the same folder always compares equal.
enum PCodePaths {
    /// Memoized (see `PCodePathMemo`): `standardizingPath` stats the disk, and the
    /// sidebar normalizes every folder on each recompute.
    static func normalize(_ path: String) -> String {
        PCodePathMemos.workspacePaths(path)
    }

    static func uncachedNormalize(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        if standardized.count > 1, standardized.hasSuffix("/") {
            return String(standardized.dropLast())
        }
        return standardized
    }

    static func abbreviate(_ path: String) -> String {
        let home = normalize(NSHomeDirectory())
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
