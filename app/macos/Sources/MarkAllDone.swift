import SwiftUI

/// The sessions Mark All Done is about. Those that may still need the user say why, and are left
/// alone unless picked by hand.
struct MarkAllDone: Identifiable {
    struct Item: Identifiable {
        /// Its sidebar row's key.
        let id: String
        let title: String
        let project: String
        let lastUsed: Date?
        let response: Date?
        /// Why it may still need the user. Nil when nothing says so.
        let hold: String?
    }

    let id = UUID()
    /// Asked on coming to To Do, rather than for.
    let startsFresh: Bool
    let items: [Item]

    var free: [Item] { items.filter { $0.hold == nil } }
    var held: [Item] { items.filter { $0.hold != nil } }
}

extension SidebarStore {
    /// To Do's sessions as Mark All Done offers them. Pins and sessions that run, failed or wait
    /// on the user are in plain sight and not among them.
    func markAllDone(startsFresh: Bool = false) -> MarkAllDone {
        let facts = rowFacts()
        let items = todoRows.filter(marksDoneWithAll).compactMap { row -> MarkAllDone.Item? in
            guard let id = row.sessionID else { return nil }
            let path = facts.historyByID[id]?.normalizedProjectPath ?? ""
            return .init(
                id: row.key, title: facts.displayTitle(for: row), project: (path as NSString).lastPathComponent,
                lastUsed: facts.recentActivityDate(for: row), response: facts.responseDate(for: row),
                hold: facts.hold(for: row))
        }
        return MarkAllDone(startsFresh: startsFresh, items: items)
    }
}

extension Workspace {
    /// Change the sidebar's view by hand. To Do starts with an offer to clear it: what
    /// collected there since it was last used was never up for deciding.
    func chooseSidebarView(_ mode: SidebarGroupMode) {
        guard sidebarList.groupMode != mode else { return }
        sidebarList.setGroupMode(mode)
        if mode == .todo { offerFreshStart() }
    }

    func offerFreshStart() { reviewAllDone(startsFresh: true) }
    func reviewAllDone() { reviewAllDone(startsFresh: false) }

    /// Ask which to mark done, once Git has said which changes were merged since.
    private func reviewAllDone(startsFresh: Bool) {
        resources.sessionHistory.findHolds(fresh: true) { [weak self] in
            guard let self, self.sidebarList.groupMode == .todo, self.sidebarList.markingAllDone == nil else { return }
            let offer = self.sidebarList.markAllDone(startsFresh: startsFresh)
            guard !(startsFresh ? offer.free : offer.items).isEmpty else { return }
            self.sidebarList.markingAllDone = offer
        }
    }

    /// Mark the `picked` sessions done. One that has replied since `offer` was made, or can't be
    /// marked any more, is left alone.
    func finish(_ offer: MarkAllDone, picked: Set<String>) {
        let facts = rowFacts
        let responses = Dictionary(offer.items.map { ($0.id, $0.response) }, uniquingKeysWith: { first, _ in first })
        let rows = sidebarList.todoRows.filter { row in
            picked.contains(row.key) && responses[row.key] == .some(facts.responseDate(for: row))
                && sidebarList.marksDoneWithAll(row)
        }
        var decided: [String: Bool] = [:]
        for row in rows {
            guard let id = row.sessionID else { continue }
            settle(true, row: row, id: id)
            decided[id] = true
        }
        resources.sessionHistory.setDone(
            decided, needingAction: Set(decided.keys.filter { reviewItems[$0]?.snapshot.status.needsAction == true }))
    }
}

struct MarkAllDoneSheet: View {
    let offer: MarkAllDone
    let finish: (_ picked: Set<String>) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<String>

    init(offer: MarkAllDone, finish: @escaping (Set<String>) -> Void) {
        self.offer = offer
        self.finish = finish
        _picked = State(initialValue: Set(offer.free.map(\.id)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(offer.startsFresh ? "Start fresh?" : "Mark All Done").font(.headline)
                Text("You can still open them from Done, at the bottom of the sidebar.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    group("Might still need you", offer.held)
                    group("Nothing waiting on you", offer.free)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // A lazy stack can't say how tall it is.
            .frame(height: min(360, CGFloat(offer.items.count) * 41 + (offer.held.isEmpty || offer.free.isEmpty ? 26 : 58)))
            HStack {
                Spacer()
                Button(offer.startsFresh ? "Keep Them" : "Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Mark \(picked.count) Done") {
                    dismiss()
                    finish(picked)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(picked.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    @ViewBuilder private func group(_ title: String, _ items: [MarkAllDone.Item]) -> some View {
        if !items.isEmpty {
            let ids = Set(items.map(\.id)), all = ids.isSubset(of: picked)
            HStack {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button(all ? "Deselect All" : "Select All") {
                    if all { picked.subtract(ids) } else { picked.formUnion(ids) }
                }
                .buttonStyle(.plain)
                .font(.subheadline)
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel("\(all ? "Deselect" : "Select") all: \(title)")
            }
            .padding(.top, 4)
            ForEach(items) { item in
                Toggle(isOn: Binding { picked.contains(item.id) } set: { on in
                    if on { picked.insert(item.id) } else { picked.remove(item.id) }
                }) {
                    Text(item.title).lineLimit(1)
                    detail(item).lineLimit(1)
                }
                .toggleStyle(.checkbox)
            }
        }
    }

    private func detail(_ item: MarkAllDone.Item) -> Text {
        if let hold = item.hold { return Text(hold).foregroundStyle(Color.pcodeAttention) }
        let age = item.lastUsed?.formatted(.relative(presentation: .numeric))
        return Text([item.project, age].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
    }
}
