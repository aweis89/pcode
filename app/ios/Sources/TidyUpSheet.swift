import SwiftUI

/// To Do's sessions that went quiet, offered for Done together. Those that may still need the
/// user say why, and are left alone unless picked by hand.
struct TidyUp: Identifiable {
    struct Item: Identifiable {
        let session: Session
        /// Why it may still need the user. Nil when nothing says so.
        let hold: String?

        var id: String { session.id }
    }

    let id = UUID()
    let days: Int
    let items: [Item]

    static func quietFor(_ days: Int) -> String { "quiet for \(days == 1 ? "a day" : "\(days) days")" }
}

struct TidyUpSheet: View {
    let tidyUp: TidyUp
    let wasAutomatic: Bool
    let finish: (_ picked: Set<String>, _ automatically: Bool?) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var picked: Set<String>
    @State private var automatically: Bool

    init(tidyUp: TidyUp, automatically: Bool, finish: @escaping (Set<String>, Bool?) -> Void) {
        self.tidyUp = tidyUp
        wasAutomatic = automatically
        self.finish = finish
        _picked = State(initialValue: Set(tidyUp.items.filter { $0.hold == nil }.map(\.id)))
        _automatically = State(initialValue: automatically)
    }

    var body: some View {
        NavigationStack {
            List {
                section("Quiet for \(tidyUp.days == 1 ? "a Day" : "\(tidyUp.days) Days")", tidyUp.items.filter { $0.hold == nil })
                section("Might Still Need You", tidyUp.items.filter { $0.hold != nil })
                Section {
                    Toggle(isOn: $automatically) {
                        Text("Do this automatically")
                        Text("Never the ones that might need you")
                    }
                    .accessibilityIdentifier("tidy automatically")
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    dismiss()
                    finish(picked, automatically == wasAutomatic ? nil : automatically)
                } label: {
                    Text(picked.isEmpty ? "Save" : "Mark \(picked.count) Done").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .accessibilityIdentifier("finish tidying")
            }
            .navigationTitle("Tidy Up")
            .navigationSubtitle("You can still open them from Done")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder private func section(_ title: String, _ items: [TidyUp.Item]) -> some View {
        if !items.isEmpty {
            Section(title) { ForEach(items) { row($0) } }
        }
    }

    private func row(_ item: TidyUp.Item) -> some View {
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
