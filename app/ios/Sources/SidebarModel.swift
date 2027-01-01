import Foundation

/// A project the sidebar can be narrowed to.
struct SidebarProject: Identifiable, Hashable {
    /// The project's folder, or its name from a pcode that doesn't send folders.
    let id: String
    let name: String

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    init(_ session: Session) {
        self.init(id: session.projectPath ?? session.project, name: session.project)
    }

    /// The same project whatever it is called: a name can gain its parent folder.
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// Every project in `sessions` by name. Folders that share a name also say where they are.
    static func all(in sessions: [Session]) -> [SidebarProject] {
        let projects = Set(sessions.map(SidebarProject.init)).filter { !$0.id.isEmpty }
        let named = Dictionary(grouping: projects, by: \.name)
        return projects.map { project in
            guard named[project.name, default: []].count > 1, project.id != project.name else { return project }
            let parent = ((project.id as NSString).deletingLastPathComponent as NSString).lastPathComponent
            return SidebarProject(id: project.id, name: "\(project.name) (\(parent))")
        }
        .sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

/// What the sidebar shows and in what order it is stepped through.
enum Sidebar {
    /// Elapsed whole units; a Mac ahead of this device shouldn't show a future age.
    static func age(since date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86400: return "\(Int(seconds / 3600))h"
        case ..<604800: return "\(Int(seconds / 86400))d"
        default: return "\(Int(seconds / 604800))w"
        }
    }

    /// The rows of a section. Folded, only the open session stays, so it is always somewhere,
    /// and in Pinned what needs the user, which never folds.
    /// Folded Read keeps one row either way: the open session, else the last one read.
    static func rows(
        in section: SessionSection, folded: Bool, open: String?, lastRead: String?,
        needsUser: (Session) -> Bool = { _ in false }
    ) -> [Session] {
        guard folded else { return section.sessions }
        if section.group == .pinned {
            return section.sessions.filter { needsUser($0) || open.map($0.isNamed) == true }
        }
        if let open, let row = section.sessions.first(where: { $0.isNamed(open) }) { return [row] }
        guard section.group == .read else { return [] }
        if let row = section.sessions.first(where: { $0.id == lastRead }) { return [row] }
        return Array(section.sessions.prefix(1))
    }

    /// `order` with `current` where it was in `before`, the order when it was opened. Reading it
    /// has moved it since, and stepping on from there would start over (the Mac's `Unread.order`).
    static func order(_ order: [String], placing current: String?, asIn before: [String]) -> [String] {
        guard let current, let was = before.firstIndex(of: current) else { return order }
        var result = order.filter { $0 != current }
        let next = before[(was + 1)...].lazy.compactMap { result.firstIndex(of: $0) }.first
        result.insert(current, at: next ?? result.endIndex)
        return result
    }

    /// The next or previous of `eligible` after `current`, wrapping around. Nil when there is
    /// none but `current`.
    static func neighbour(
        in order: [String], of current: String?, forward: Bool, where eligible: (String) -> Bool = { _ in true }
    ) -> String? {
        guard let current, let start = order.firstIndex(of: current) else {
            return forward ? order.first(where: eligible) : order.last(where: eligible)
        }
        let count = order.count
        for step in 1..<max(count, 1) {
            let candidate = order[(start + (forward ? step : count - step)) % count]
            if eligible(candidate) { return candidate }
        }
        return nil
    }

    /// Folded groups are remembered as text, for `AppStorage`.
    static let foldedAtFirst = [SessionGroup.done, .read].map(\.rawValue).joined(separator: ",")

    static func folded(_ stored: String) -> Set<SessionGroup> {
        // What needs the user never folds.
        Set(stored.split(separator: ",").compactMap { SessionGroup(rawValue: String($0)) }).subtracting([.needs])
    }

    static func toggling(_ group: SessionGroup, in stored: String) -> String {
        folded(stored).symmetricDifference([group]).map(\.rawValue).sorted().joined(separator: ",")
    }
}
