import Foundation
import SwiftUI

/// Where a row's fork relatives are when they aren't nested with it, and the family its menu
/// and Peek card list. Compared as part of the row's props.
struct SidebarForkLink: Equatable {
    struct Member: Equatable, Identifiable {
        let id: String
        let title: String
        /// Levels below the family's oldest listed session.
        var depth = 0
        /// What it is doing, or else the section it is in.
        var status: String?
        var activity: SessionPane.Activity?
        var needsUser = false

        /// Its line in the row's menu, indented as a tree.
        var menuTitle: String {
            String(repeating: "    ", count: min(depth, 4)) + [title, status].compactMap { $0 }.joined(separator: " · ")
        }
    }

    /// This row's session.
    let id: String
    /// The session this row was forked from.
    var parent: Member?
    /// Unfinished forks listed in another section.
    var forks: [Member] = []
    /// Everyone in the family, this row included, parents first.
    var family: [Member] = []
    /// Its parent isn't drawn above it, or forks of it still to finish aren't below it. A mark
    /// on the row says so.
    var isApart = false
    /// Part of the family, done or not, isn't drawn with this row.
    var isSplit = false
    /// The selected session is another member of this family.
    var isRelatedToSelection = false

    var others: [Member] { family.filter { $0.id != id } }
    /// The family as an indented tree, for a tooltip.
    var outline: String { family.map(\.menuTitle).joined(separator: "\n") }
}

/// Fork relationships across the rows of the lists that cross folders.
///
/// A family travels together inside a section: forks go directly under their parent, and the
/// family stands where its first member would. It isn't pulled across sections, which say what
/// state a session is in, so relatives in different sections link to each other instead.
struct SidebarForkFamilies {
    typealias Row = SidebarRowList.FolderRow

    private struct Listed {
        let row: SidebarRow
        let folderPath: String
        /// Which of the lists passed in holds it.
        let list: Int
        let kind: SidebarFlatSectionKind?

        /// Relatives in the same one are drawn as a tree. Lists without sections draw none.
        var place: [String] { kind == nil ? ["\(list)"] : ["\(list)", folderPath] }
    }

    private let facts: SidebarRowFacts
    private let selectedID: String?
    private var parents: [String: String] = [:]
    private var listed: [String: Listed] = [:]
    private var order: [String] = []
    private var families: [String: [SidebarForkLink.Member]] = [:]
    /// Unfinished forks by their closest relative above in each other list.
    private var forksElsewhere: [String: [SidebarForkLink.Member]] = [:]

    /// `lists` are the view's sections, or its one unsectioned list with a nil kind. Without
    /// `links`, only `nested` can be asked, which spares resolving every relative's status.
    init(
        _ lists: [(kind: SidebarFlatSectionKind?, entries: [Row])], facts: SidebarRowFacts, selectedKey: String? = nil,
        links: Bool = true
    ) {
        self.facts = facts
        var selected: String?
        for (index, list) in lists.enumerated() {
            for entry in list.entries {
                guard let id = Self.sessionID(entry.row), listed[id] == nil else { continue }
                if entry.row.key == selectedKey { selected = id }
                listed[id] = Listed(row: entry.row, folderPath: entry.folderPath, list: index, kind: list.kind)
                order.append(id)
                if let parent = facts.forkedFrom(for: entry.row), !parent.isEmpty, parent != id { parents[id] = parent }
            }
        }
        selectedID = selected
        guard !parents.isEmpty else { return }
        // Parents that aren't listed (put away long ago) still link their forks together.
        for var id in Array(parents.values) {
            while parents[id] == nil, listed[id] == nil,
                  let parent = facts.historyByID[id]?.forkedFrom, !parent.isEmpty, parent != id {
                parents[id] = parent
                id = parent
            }
        }
        cutLoops()
        if links {
            families = buildFamilies()
            forksElsewhere = buildForksElsewhere()
        }
    }

    /// Bad data can fork sessions from each other. Cut each loop in one fixed place, so the
    /// rows come out in the same order however they went in.
    private mutating func cutLoops() {
        var checked: Set<String> = []
        for id in Array(parents.keys) {
            var path: [String] = []
            var onPath: Set<String> = []
            var current: String? = id
            while let node = current, checked.insert(node).inserted {
                path.append(node)
                onPath.insert(node)
                current = parents[node]
            }
            if let node = current, onPath.contains(node), let start = path.firstIndex(of: node),
               let first = path[start...].min() {
                parents[first] = nil
            }
        }
    }

    /// A blank draft is not a session yet, even when it was opened from one.
    private static func sessionID(_ row: SidebarRow) -> String? {
        if case .pane(let pane) = row, pane.isBlank { return nil }
        guard let id = row.sessionID, !id.isEmpty else { return nil }
        return id
    }

    /// Parent first, up to the oldest one known.
    private func ancestors(of id: String) -> [String] {
        var result: [String] = []
        var current = id
        while let parent = parents[current] {
            result.append(parent)
            current = parent
        }
        return result
    }

    private func root(of id: String) -> String {
        ancestors(of: id).last ?? id
    }

    // MARK: Travelling together

    /// `entries` with each family gathered and its forks under their parents. `nesting` is nil
    /// for a row that isn't nested and has nothing nested under it.
    func nested(_ entries: [Row]) -> [(entry: Row, nesting: SidebarForkTree.Entry?)] {
        guard !parents.isEmpty else { return entries.map { ($0, nil) } }
        var indexByID: [String: Int] = [:]
        for (index, entry) in entries.enumerated() {
            if let id = Self.sessionID(entry.row), indexByID[id] == nil { indexByID[id] = index }
        }
        // Forks of a parent that isn't here still belong side by side.
        var clusters: [[Int]] = []
        var clusterByRoot: [String: Int] = [:]
        for (index, entry) in entries.enumerated() {
            guard let id = Self.sessionID(entry.row), indexByID[id] == index else {
                clusters.append([index])
                continue
            }
            let root = root(of: id)
            if let cluster = clusterByRoot[root] {
                clusters[cluster].append(index)
            } else {
                clusterByRoot[root] = clusters.count
                clusters.append([index])
            }
        }
        let items = clusters.joined().map { index in
            let entry = entries[index]
            let id = Self.sessionID(entry.row)
            // Skips an ancestor that is in another section. A nested row doesn't name its
            // project, so it has to be its parent's.
            let above = id.flatMap { id in
                ancestors(of: id).first { ancestor in
                    indexByID[ancestor].map { entries[$0].folderPath == entry.folderPath } == true
                }
            }
            return SidebarForkTree.Item(id: index, sessionID: id, forkedFrom: above, tier: 0, title: "")
        }
        return SidebarForkTree.layout(items: items).map { node in
            let entry = entries[node.id]
            guard node.isNested || node.directChildCount > 0 else { return (entry, nil) }
            return (entry, SidebarForkTree.Entry(
                row: entry.row, depth: node.depth, isFork: node.isFork,
                isFirstSibling: node.isFirstSibling, isLastSibling: node.isLastSibling,
                ancestorHasMoreSiblings: node.ancestorHasMoreSiblings,
                directChildCount: node.directChildCount, totalDescendantCount: node.totalDescendantCount,
                // Done is how a worklist puts forks away, so there is nothing to fold here.
                isCollapsed: false, collapseControl: SidebarForkTree.CollapseControl.none, parentTitle: nil))
        }
    }

    // MARK: Links

    /// What `row` shows of relatives that aren't drawn with it; nil outside a family.
    func link(for row: SidebarRow) -> SidebarForkLink? {
        Self.sessionID(row).flatMap(link(forSession:))
    }

    func link(forSession id: String) -> SidebarForkLink? {
        guard !families.isEmpty, listed[id] != nil, let family = families[root(of: id)] else { return nil }
        let parent = parents[id].flatMap { parent in family.first { $0.id == parent } }
        let forks = forksElsewhere[id] ?? []
        return SidebarForkLink(
            id: id, parent: parent, forks: forks, family: family,
            isApart: !forks.isEmpty || parent.map { !drawsTogether($0.id, id) } == true,
            isSplit: family.contains { $0.id != id && !drawsTogether($0.id, id) },
            isRelatedToSelection: selectedID.map { selected in
                selected != id && family.contains { $0.id == selected }
            } ?? false)
    }

    /// Whether two relatives are in one tree: in the same section, and of one project.
    private func drawsTogether(_ first: String, _ second: String) -> Bool {
        guard let a = listed[first], let b = listed[second], a.kind != nil else { return false }
        return a.place == b.place
    }

    private func buildForksElsewhere() -> [String: [SidebarForkLink.Member]] {
        var result: [String: [SidebarForkLink.Member]] = [:]
        for member in families.values.joined() {
            guard let own = listed[member.id], own.kind != .done else { continue }
            // Forks in the same section and project are drawn there. Only the closest relative
            // in each other place counts this one, not every ancestor.
            var counted: Set<[String]> = own.kind == nil ? [] : [own.place]
            for ancestor in ancestors(of: member.id) {
                if let place = listed[ancestor]?.place, counted.insert(place).inserted {
                    result[ancestor, default: []].append(member)
                }
            }
        }
        return result
    }

    private func buildFamilies() -> [String: [SidebarForkLink.Member]] {
        var idsByRoot: [String: [String]] = [:]
        var known: Set<String> = []
        for id in order {
            let line = [id] + ancestors(of: id)
            for member in line where listed[member] != nil || facts.historyByID[member] != nil {
                if known.insert(member).inserted { idsByRoot[root(of: member), default: []].append(member) }
            }
        }
        return idsByRoot.compactMapValues { ids in
            guard ids.count > 1 else { return nil }
            let members = Set(ids)
            var children: [String: [String]] = [:]
            var tops: [String] = []
            for id in ids {
                if let parent = parents[id], members.contains(parent) {
                    children[parent, default: []].append(id)
                } else {
                    tops.append(id)
                }
            }
            var result: [SidebarForkLink.Member] = []
            func visit(_ id: String, depth: Int) {
                result.append(member(id, depth: depth))
                for child in children[id] ?? [] { visit(child, depth: depth + 1) }
            }
            for top in tops { visit(top, depth: 0) }
            return result
        }
    }

    private func member(_ id: String, depth: Int) -> SidebarForkLink.Member {
        guard let listed = listed[id] else {
            return .init(id: id, title: facts.historyByID[id]?.label ?? "", depth: depth)
        }
        let activity = facts.activity(for: listed.row)
        let status: String? = switch activity {
        case .running: "Running"
        case .waiting: "Needs You"
        case .failed: "Failed"
        case .idle: listed.kind?.title
        }
        return .init(
            id: id, title: facts.displayTitle(for: listed.row), depth: depth, status: status, activity: activity,
            needsUser: activity == .waiting || activity == .failed)
    }
}

// MARK: - Views

/// Marks a row whose fork relatives are elsewhere in the list, with how many unfinished forks
/// that is. Click opens the relative, or offers them all in a menu, mounted only under the
/// pointer (`hoverControlsMounted`).
struct SidebarForkMark: View {
    let link: SidebarForkLink
    let compact: Bool
    let mountsMenu: Bool
    let open: (String) -> Void

    private var help: String { "Fork family\n\(link.outline)" }

    var body: some View {
        Group {
            if link.others.count == 1, let other = link.others.first {
                Button { open(other.id) } label: { label }
                    .buttonStyle(.plain)
            } else if !mountsMenu {
                label
            } else {
                Menu {
                    SidebarForkMenuItems(members: link.family, currentID: link.id, open: open)
                } label: { label }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
            }
        }
        .focusable(false)
        .help(help)
        .accessibilityLabel(help)
    }

    private var label: some View {
        let color: Color = link.forks.contains(where: \.needsUser) ? .orange
            : link.isRelatedToSelection ? .accentColor : Color.primary.opacity(0.75)
        return HStack(spacing: 2) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: compact ? 7.5 : 8, weight: .medium))
            if !link.forks.isEmpty {
                Text("\(link.forks.count)")
                    .font(.system(size: compact ? 9 : 9.5, weight: .medium, design: .rounded))
                    .monospacedDigit()
            }
        }
        .foregroundStyle(color)
        .padding(.horizontal, compact ? 3.5 : 4)
        .frame(height: compact ? 13 : 15)
        .background(Capsule().fill(color.opacity(0.13)))
        .contentShape(Capsule())
    }
}

/// The sessions whose rows are pointed out because the pointer is on a fork relative. Its own
/// object, so moving the pointer never republishes the list.
@MainActor
final class ForkSpotlight: ObservableObject {
    /// Long enough that sweeping the pointer down the sidebar doesn't flash the rows.
    static let dwell: TimeInterval = 0.15

    @Published private(set) var sessionIDs: Set<String> = []
    private var source: String?
    private var pending: DispatchWorkItem?

    /// `source` is what the pointer is on, and the only one that can `hide` this again: one
    /// row's exit can arrive after the next row's enter.
    func show(_ ids: Set<String>, from source: String) {
        pending?.cancel()
        self.source = source
        if !sessionIDs.isEmpty { sessionIDs = [] }
        let work = DispatchWorkItem { [weak self] in self?.sessionIDs = ids }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dwell, execute: work)
    }

    func hide(from source: String) {
        if self.source == source { clear() }
    }

    func clear() {
        pending?.cancel()
        source = nil
        if !sessionIDs.isEmpty { sessionIDs = [] }
    }
}

/// Washes a row while a fork relative of it is pointed at.
struct ForkSpotlightWash: View {
    @ObservedObject var spotlight: ForkSpotlight
    let sessionID: String
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isLit = spotlight.sessionIDs.contains(sessionID)
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.accentColor.opacity(isLit ? 0.16 : 0))
            .animation(Motion.micro(reduceMotion: reduceMotion), value: isLit)
            .accessibilityHidden(true)
    }
}

/// The peeked session's fork family at the top of its card, when the list can't show it as
/// one tree. Click another session to open it.
struct PeekForkFamily: View {
    let sessionID: String
    let workspace: Workspace
    @ObservedObject var list: SidebarStore
    /// Activity and titles come from these.
    @ObservedObject var resources: Workspace.Resources

    private static let rowHeight: CGFloat = 24
    private static let maxRows = 6

    var body: some View {
        if let link = list.forkLink(forSession: sessionID), link.isSplit {
            VStack(spacing: 0) {
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        ForEach(link.family) { member in
                            Row(member: member, isCurrent: member.id == sessionID, spotlight: workspace.forkSpotlight) {
                                open(member.id)
                            }
                            .frame(height: Self.rowHeight)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: CGFloat(min(link.family.count, Self.maxRows)) * Self.rowHeight)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                Divider()
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Fork family")
        }
    }

    private func open(_ id: String) {
        // Opening one that another window shows only brings that window forward.
        if let pane = workspace.panes.first(where: { $0.sessionID == id }), workspace.otherOwner(of: pane) != nil {
            workspace.peek.dismiss(restoreFocus: false)
        }
        workspace.openForkRelative(id)
    }

    private struct Row: View {
        let member: SidebarForkLink.Member
        let isCurrent: Bool
        let spotlight: ForkSpotlight
        let open: () -> Void
        @State private var hovering = false

        private var source: String { "peek-\(member.id)" }

        var body: some View {
            Group {
                if isCurrent {
                    label.accessibilityElement(children: .ignore)
                } else {
                    Button(action: open) { label }
                }
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { inside in
                hovering = inside
                if inside { spotlight.show([member.id], from: source) } else { spotlight.hide(from: source) }
            }
            .onDisappear { spotlight.hide(from: source) }
            .accessibilityLabel([member.title, member.status].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(isCurrent ? .isSelected : [])
        }

        private var label: some View {
            HStack(spacing: 6) {
                Group {
                    if let activity = member.activity, activity != .idle {
                        ActivityIndicator(activity: activity, compact: true)
                    } else if member.depth > 0 {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(width: 12, height: 12)
                Text(member.title)
                    .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                    .foregroundStyle(Color.primary.opacity(isCurrent || hovering ? 0.95 : 0.8))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if let status = member.status {
                    Text(status)
                        .font(.system(size: 11))
                        .foregroundStyle(member.needsUser ? Color.orange : .secondary)
                        .fixedSize()
                }
            }
            .padding(.leading, 6 + CGFloat(min(member.depth, 4)) * 14)
            .padding(.trailing, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(hovering && !isCurrent ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
    }
}

/// Fork family members as menu items, the row's own ticked.
struct SidebarForkMenuItems: View {
    let members: [SidebarForkLink.Member]
    let currentID: String?
    let open: (String) -> Void

    var body: some View {
        ForEach(members) { member in
            if member.id == currentID {
                Toggle(member.menuTitle, isOn: .constant(true))
            } else {
                Button(member.menuTitle) { open(member.id) }
            }
        }
    }
}
