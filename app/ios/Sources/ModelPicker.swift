import SwiftUI

/// The model and effort a session runs on, or will.
struct ModelChoice: Equatable {
    /// A model, `auto` or `team:NAME`. Empty for the project's usual one.
    var model = ""
    /// Empty for the model's usual effort, or when it takes none.
    var effort = ""
}

enum ModelName {
    private static let providers = [
        "claude": "Claude", "anthropic": "Anthropic", "openai": "OpenAI",
        "openai-codex": "Codex", "google": "Google", "google-cloud": "Google Cloud",
        "antigravity": "Antigravity", "grok": "Grok", "openrouter": "OpenRouter",
    ]

    /// `claude` in `claude:claude-opus-5-6`; empty for Auto.
    static func provider(_ model: String) -> String {
        model.contains(":") ? String(model.prefix { $0 != ":" }) : ""
    }

    static func providerTitle(_ provider: String) -> String {
        switch provider {
        case "": "Automatic"
        case "team": "Teams"
        default: providers[provider] ?? provider.capitalized
        }
    }

    /// `opus-5-6` for `claude:claude-opus-5-6`.
    static func short(_ model: String) -> String {
        if model.isEmpty { return "Default model" }
        if model == "auto" { return "Auto" }
        let name = model.split(separator: ":", maxSplits: 1).last.map(String.init) ?? model
        return name.hasPrefix("claude-") ? String(name.dropFirst("claude-".count)) : name
    }

    static func effort(_ effort: String) -> String {
        effort == "xhigh" ? "Extra High" : effort.capitalized
    }
}

/// The button that shows the model and effort, and opens their picker. The picker is its
/// screen's sheet (`modelPicker`): one on a button in a row that changes as a turn ends
/// may never show, and leaves the button dead.
struct ModelPill: View {
    /// What to call it as a form's row, which then opens the picker wherever it is tapped.
    var title: String?
    let choice: ModelChoice
    @Binding var isPicking: Bool

    @Environment(Gateway.self) private var gateway

    var body: some View {
        Button { isPicking = true } label: {
            if let title {
                HStack {
                    Text(title)
                    Spacer()
                    pill
                }
                .contentShape(.rect)
            } else {
                pill
            }
        }
        .buttonStyle(.plain)
        .disabled(gateway.models.isEmpty)
        .accessibilityIdentifier("model")
    }

    private var pill: some View {
        HStack(spacing: 5) {
            Image(systemName: "cpu").imageScale(.small)
            Text(ModelName.short(choice.model)).lineLimit(1).truncationMode(.middle)
            if !choice.effort.isEmpty, choice.effort != "default" {
                Text(ModelName.effort(choice.effort)).foregroundStyle(.secondary).lineLimit(1)
            }
            Image(systemName: "chevron.up.chevron.down")
                .imageScale(.small).foregroundStyle(.secondary)
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(.tertiarySystemFill), in: .capsule)
    }
}

extension View {
    /// The picker a `ModelPill` on this screen opens.
    func modelPicker(
        isPresented: Binding<Bool>, choice: ModelChoice,
        onChange: @escaping (ModelChoice) async -> String?
    ) -> some View {
        sheet(isPresented: isPresented) {
            ModelPicker(choice: choice, onChange: onChange)
                .presentationDetents([.medium, .large])
        }
    }
}

private struct ModelPicker: View {
    let choice: ModelChoice
    /// Changes one of the two; nil once done, else why not.
    let onChange: (ModelChoice) async -> String?

    @Environment(Gateway.self) private var gateway
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var changing: ModelChoice?
    @State private var problem: String?

    private var shown: ModelChoice { changing ?? choice }

    private var takesEffort: Bool {
        // What the session says wins: an effort shown is one that can be changed.
        !choice.effort.isEmpty
            || (gateway.models.first { $0.id == shown.model }?.effort ?? shown.model.isEmpty)
    }

    /// Models by provider, in the order the Mac lists them.
    private var sections: [(provider: String, models: [Model])] {
        var order: [String] = []
        var groups: [String: [Model]] = [:]
        for model in gateway.models where search.isEmpty
            || model.id.localizedCaseInsensitiveContains(search)
            || ModelName.providerTitle(ModelName.provider(model.id))
                .localizedCaseInsensitiveContains(search) {
            let provider = ModelName.provider(model.id)
            if groups[provider] == nil { order.append(provider) }
            groups[provider, default: []].append(model)
        }
        return order.map { ($0, groups[$0] ?? []) }
    }

    var body: some View {
        NavigationStack {
            List {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.red)
                }
                if search.isEmpty, takesEffort {
                    Section("Effort") {
                        Picker("Effort", selection: Binding { shown.effort } set: { effort in
                            change(ModelChoice(model: choice.model, effort: effort), closes: false)
                        }) {
                            ForEach(gateway.efforts, id: \.self) { effort in
                                Text(effort == "xhigh" ? "X-High" : ModelName.effort(effort)).tag(effort)
                            }
                        }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                    }
                }
                ForEach(sections, id: \.provider) { section in
                    Section(ModelName.providerTitle(section.provider)) {
                        ForEach(section.models) { model in row(model) }
                    }
                }
            }
            .searchable(
                text: $search, placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Model or provider")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(changing != nil)
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func row(_ model: Model) -> some View {
        Button {
            // The effort is the model's own, so a new model starts on its usual one.
            change(ModelChoice(model: model.id), closes: true)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ModelName.short(model.id))
                    if !model.detail.isEmpty {
                        Text(model.detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if changing?.model == model.id, choice.model != model.id {
                    ProgressView()
                } else if choice.model == model.id {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(model.id)
    }

    private func change(_ new: ModelChoice, closes: Bool) {
        guard new != choice else { return }
        changing = new
        problem = nil
        Task {
            problem = await onChange(new)
            changing = nil
            if closes, problem == nil { dismiss() }
        }
    }
}
