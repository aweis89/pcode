import Foundation

/// Which saved sessions were forked from which, read once per history load: views ask about
/// forks on every update, and few of the saved sessions are any.
struct SavedForks: Equatable {
    /// Fork to parent, archived sessions included.
    var parents: [String: String] = [:]
    /// The archived sessions among them. Nothing else in the app lists those.
    var archived: [String: SessionInfo] = [:]

    init(listed: [SessionInfo] = [], archived: [SessionInfo] = []) {
        for info in listed + archived {
            if let parent = info.forkedFrom, !parent.isEmpty, parent != info.id { parents[info.id] = parent }
        }
        guard !parents.isEmpty else { return }
        let related = Set(parents.keys).union(parents.values)
        for info in archived where related.contains(info.id) { self.archived[info.id] = info }
    }
}

/// A session and everything it was forked from or into, as a tree.
struct ForkFamily: Equatable {
    struct Member: Equatable, Identifiable {
        enum Presence { case listed, archived, deleted }

        let id: String
        var title: String
        var presence = Presence.listed
        var activity: SessionPane.Activity = .idle
        var isUnread = false
        /// What it is doing, or else that it is finished with.
        var status: String?
        /// When its latest response finished, the same as on its sidebar row. Forking or changing
        /// the model saves the session too and counts, so the UI says "Last active". Nil while a
        /// turn is under way: its session is saved as of the turn's start.
        var lastResponse: Date?
        var layout: SidebarForkTree.LaidOut<String>

        var needsUser: Bool { activity == .waiting || activity == .failed }
        var canOpen: Bool { presence == .listed }

        /// The status and how long ago it last responded, which tells forks with the same title apart.
        func detail(now: Date) -> String? {
            let parts = [status, TimeFormat.relative(lastResponse, now: now)].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    /// Parents first, siblings oldest first.
    let members: [Member]

    /// Without the placeholder for a deleted parent.
    var count: Int { members.count { $0.presence != .deleted } }

    func contains(_ id: String?) -> Bool { members.contains { $0.id == id } }

    /// What the rest of the family is up to, for the dot on `id`'s button.
    func activity(besides id: String?) -> SessionPane.Activity {
        let others = members.filter { $0.id != id }
        if others.contains(where: \.needsUser) { return .waiting }
        return others.contains { $0.activity == .running } ? .running : .idle
    }
}

/// On the sidebar row of a session with fork relatives.
struct ForkMark: Equatable {
    var parentTitle: String?
}

/// Every fork relationship, from all sessions rather than from what the sidebar lists, so a
/// family is the same wherever it is asked for.
struct ForkFamilies {
    private let facts: SidebarRowFacts
    private var parents: [String: String]
    private var children: [String: [String]] = [:]

    init(_ facts: SidebarRowFacts) {
        self.facts = facts
        // What is running knows of forks the last history load didn't.
        parents = facts.savedForks.parents
        for (id, host) in facts.hosts {
            if parents[id] == nil, let parent = host.forkedFrom, parent != id { parents[id] = parent }
        }
        for pane in facts.panes where !pane.isBlank {
            if let id = pane.sessionID, parents[id] == nil, let parent = pane.forkedFrom, !parent.isEmpty, parent != id {
                parents[id] = parent
            }
        }
        cutLoops()
        for (id, parent) in parents { children[parent, default: []].append(id) }
    }

    /// Bad data can fork sessions from each other. Cut each loop in one fixed place, so the
    /// family is the same each time.
    private mutating func cutLoops() {
        var checked: Set<String> = []
        for id in Array(parents.keys) {
            var path: [String] = []
            var current: String? = id
            while let node = current, checked.insert(node).inserted {
                path.append(node)
                current = parents[node]
            }
            if let node = current, let start = path.firstIndex(of: node), let first = path[start...].min() {
                parents[first] = nil
            }
        }
    }

    /// The family's sessions that still exist, and its oldest one, which may not.
    private func related(to id: String) -> (root: String, ids: [String])? {
        guard parents[id] != nil || children[id] != nil else { return nil }
        var root = id
        while let parent = parents[root] { root = parent }
        var ids: [String] = []
        var next = [root]
        while let current = next.popLast() {
            ids.append(current)
            next += children[current] ?? []
        }
        guard ids.count(where: exists) > 1 else { return nil }
        return (root, ids)
    }

    private func pane(_ id: String) -> SessionPane? {
        facts.panes.first { $0.sessionID == id && !$0.isBlank }
    }

    private func exists(_ id: String) -> Bool {
        facts.historyByID[id] != nil || facts.savedForks.archived[id] != nil || facts.hosts[id] != nil
            || pane(id) != nil
    }

    /// Nil for a session with no relatives left.
    func mark(for id: String?) -> ForkMark? {
        guard let id, related(to: id) != nil else { return nil }
        return ForkMark(parentTitle: parents[id].flatMap { exists($0) ? title(of: $0) : nil })
    }

    /// Nil for a session with no relatives left.
    func family(of id: String?, now: Date = Date()) -> ForkFamily? {
        guard let id, let related = related(to: id) else { return nil }
        // Deleted sessions are left out, unless they hold the rest together.
        let ids = related.ids.filter { exists($0) || children[$0] != nil }
        let born = Dictionary(uniqueKeysWithValues: ids.map { ($0, created($0) ?? .distantFuture) })
        let items = ids.sorted { (born[$0]!, $0) < (born[$1]!, $1) }.map {
            SidebarForkTree.Item(id: $0, sessionID: $0, forkedFrom: parents[$0], tier: 0, title: "")
        }
        return ForkFamily(members: SidebarForkTree.layout(items: items).map { member($0, now: now) })
    }

    private func created(_ id: String) -> Date? {
        if let info = facts.historyByID[id] ?? facts.savedForks.archived[id] { return info.createdDate }
        return pane(id)?.sortDate(saved: nil)
    }

    private func row(_ id: String) -> SidebarRow? {
        pane(id).map(SidebarRow.pane) ?? facts.historyByID[id].map(SidebarRow.dormant)
    }

    private func title(of id: String) -> String {
        row(id).map(facts.displayTitle(for:)) ?? facts.savedForks.archived[id]?.label
            ?? facts.hosts[id]?.title ?? ""
    }

    private func member(_ layout: SidebarForkTree.LaidOut<String>, now: Date) -> ForkFamily.Member {
        let id = layout.id
        guard exists(id) else {
            return .init(id: id, title: "Deleted session", presence: .deleted, layout: layout)
        }
        guard let row = row(id) else {
            if let info = facts.savedForks.archived[id] {
                return .init(
                    id: id, title: info.label, presence: .archived, status: "Archived",
                    lastResponse: info.updatedDate, layout: layout)
            }
            return .init(
                id: id, title: title(of: id),
                activity: facts.hosts[id]?.isWorking == true ? .running : .idle, layout: layout)
        }
        let resolution = facts.statusResolution(for: row)
        let activity = resolution.activity
        let isMidTurn = activity == .running || (activity == .waiting && !resolution.waitsOnFlagOnly)
        let status: String? = switch activity {
        case .running: "Running"
        case .waiting: "Needs You"
        case .failed: "Failed"
        case .idle:
            facts.isDone(row, activity: activity, isPinned: facts.starredIDs.contains(id), now: now) ? "Done" : nil
        }
        return .init(
            id: id, title: facts.displayTitle(for: row), activity: activity, isUnread: facts.isUnread(row),
            status: status, lastResponse: isMidTurn ? nil : facts.responseDate(for: row), layout: layout)
    }
}

/// Where a fork's copied conversation ends and its own begins (the journal's `forked` record).
struct ForkOrigin: Equatable {
    let sourceID: String
    /// What the original was called when it was forked.
    let title: String

    static let lead = "Forked from "
    /// A fork of this fork copies the mark too, so it must stay true there.
    static let trail = ". Nothing below is in the original."

    /// The original's name in the row, which links to it.
    var sourceName: String {
        title.isEmpty ? "session \(sourceID.prefix(8))" : ConversationTurnNode.singleLineExcerpt(title, limit: 60)
    }

    var label: String { Self.lead + sourceName + Self.trail }

    var sourceURL: URL? {
        PCode.valid(sourceID, length: 1...64) ? URL(string: "pcode://session/\(sourceID)") : nil
    }
}
