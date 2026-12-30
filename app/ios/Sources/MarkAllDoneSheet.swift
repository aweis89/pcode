import SwiftUI

/// The sessions Mark All Done is about. Those that may still need the user say why, and are left
/// alone unless picked by hand.
struct MarkAllDone: Identifiable {
    struct Item: Identifiable {
        let session: Session
        /// Why it may still need the user. Nil when nothing says so.
        let hold: String?

        var id: String { session.id }
    }

    let id = UUID()
    /// Asked on coming to To Do, rather than for.
    let startsFresh: Bool
    let items: [Item]

    var free: [Item] { items.filter { $0.hold == nil } }
    var held: [Item] { items.filter { $0.hold != nil } }
}

struct MarkAllDoneSheet: View {
    let offer: MarkAllDone
    let finish: (_ picked: Set<String>) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var picked: Set<String>

    init(offer: MarkAllDone, finish: @escaping (Set<String>) -> Void) {
        self.offer = offer
        self.finish = finish
        _picked = State(initialValue: Set(offer.free.map(\.id)))
    }

    var body: some View {
        NavigationStack {
            List {
                section("Might Still Need You", offer.held)
                section("Nothing Waiting on You", offer.free)
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    dismiss()
                    finish(picked)
                } label: {
                    Text("Mark \(picked.count) Done").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(picked.isEmpty)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .accessibilityIdentifier("mark picked done")
            }
            .navigationTitle(offer.startsFresh ? "Start Fresh?" : "Mark All Done")
            .navigationSubtitle("You can still open them from Done")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(offer.startsFresh ? "Keep Them" : "Cancel", systemImage: "xmark") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder private func section(_ title: String, _ items: [MarkAllDone.Item]) -> some View {
        if !items.isEmpty {
            let ids = Set(items.map(\.id)), all = ids.isSubset(of: picked)
            Section {
                ForEach(items) { row($0) }
            } header: {
                HStack {
                    Text(title)
                    Spacer()
                    Button(all ? "Deselect All" : "Select All") {
                        if all { picked.subtract(ids) } else { picked.formUnion(ids) }
                    }
                    .font(.subheadline)
                    .accessibilityLabel("\(all ? "Deselect" : "Select") all: \(title)")
                }
            }
        }
    }

    private func row(_ item: MarkAllDone.Item) -> some View {
        let isPicked = picked.contains(item.id)
        return Button {
            if isPicked { picked.remove(item.id) } else { picked.insert(item.id) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isPicked ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.session.title).lineLimit(2)
                    if let hold = item.hold {
                        Text(hold).font(.caption).foregroundStyle(SessionGroupTint.needsText(for: scheme)).lineLimit(2)
                    } else {
                        Text("\(item.session.project) · \(item.session.updatedAt, format: .relative(presentation: .numeric))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }
}
