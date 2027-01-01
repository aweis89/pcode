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

    /// `Opus 5.6` for `claude:claude-opus-5-6`.
    static func short(_ model: String) -> String {
        model.isEmpty ? "Set by your Mac" : ModelShorthand.name(model)
    }

    static func effort(_ effort: String) -> String {
        effort == "xhigh" ? "Extra High" : effort.capitalized
    }
}

/// Anchor the picker to the model control. In a compact window it adapts to a sheet.
struct ModelPill: View {
    /// What to call it as a form's row, which then opens the picker wherever it is tapped.
    var title: String?
    let choice: ModelChoice
    /// The Mac is being asked which model it is.
    var isLoading = false
    /// Side threads only run on single models (`provider:model`), not `auto` or `team:*`.
    var allowTeamsAndAuto = true
    /// Label for the default/inherited option (e.g. `"Same as chat"` for `/btw`), always shown
    /// even when the conversation runs `auto` or a team whose underlying model isn't named.
    var defaultLabel: String? = nil
    /// Underlying model ID when `defaultLabel` is set, shown beside it (e.g. `Same · Opus 5.6`).
    var inheritedModel: String? = nil
    let onChange: (ModelChoice) async -> String?
    @State private var isPicking = false

    @Environment(Gateway.self) private var gateway

    var body: some View {
        Button {
            gateway.refreshModelOrder()
            isPicking = true
        } label: {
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
        .popover(isPresented: $isPicking) {
            ModelPicker(
                choice: choice, allowTeamsAndAuto: allowTeamsAndAuto,
                defaultLabel: defaultLabel, inheritedModel: inheritedModel, onChange: onChange)
                // Ideal, so that a popover takes it and a sheet doesn't. The size class can't tell
                // them apart: it is compact in an iPad's sheet, over which this is still a popover.
                .frame(idealWidth: 400, idealHeight: 480)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.medium, .large])
        }
    }

    private var pillLabel: String {
        if choice.model.isEmpty {
            if let inheritedModel, !inheritedModel.isEmpty {
                return "Same · \(ModelName.short(inheritedModel))"
            }
            if let defaultLabel { return defaultLabel }
        }
        return ModelName.short(choice.model)
    }

    private var pill: some View {
        HStack(spacing: 5) {
            Image(systemName: "cpu").imageScale(.small)
            if isLoading {
                ProgressView().controlSize(.mini).accessibilityLabel("Loading model")
            } else {
                Text(pillLabel).lineLimit(1).truncationMode(.middle)
            }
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

/// Keep the Mac's frequent order while searching, without repeating a match under its provider.
struct ModelResults {
    let frequent: [Model]
    let sections: [(provider: String, models: [Model])]

    init(models: [Model], frequent: [String], search: String) {
        let matches = models.filter { model in
            search.isEmpty || model.id.localizedCaseInsensitiveContains(search)
                || ModelName.short(model.id).localizedCaseInsensitiveContains(search)
                || ModelName.providerTitle(ModelName.provider(model.id)).localizedCaseInsensitiveContains(search)
        }
        self.frequent = frequent.compactMap { id in matches.first { $0.id == id } }
        var order: [String] = []
        var groups: [String: [Model]] = [:]
        for model in matches where !frequent.contains(model.id) {
            let provider = ModelName.provider(model.id)
            if groups[provider] == nil { order.append(provider) }
            groups[provider, default: []].append(model)
        }
        sections = order.map { ($0, groups[$0] ?? []) }
    }
}

private struct ModelPicker: View {
    let choice: ModelChoice
    var allowTeamsAndAuto = true
    var defaultLabel: String? = nil
    var inheritedModel: String? = nil
    /// Changes one of the two; nil once done, else why not.
    let onChange: (ModelChoice) async -> String?

    @Environment(Gateway.self) private var gateway
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var changing: ModelChoice?
    @State private var problem: String?

    private var shown: ModelChoice { changing ?? choice }

    private var availableModels: [Model] {
        guard !allowTeamsAndAuto else { return gateway.models }
        return gateway.models.filter { $0.id.contains(":") && !$0.id.hasPrefix("team:") }
    }

    private var effectiveModelID: String {
        shown.model.isEmpty ? (inheritedModel ?? "") : shown.model
    }

    private var takesEffort: Bool {
        // What the session says wins: an effort shown is one that can be changed.
        !choice.effort.isEmpty
            || (gateway.models.first { $0.id == effectiveModelID }?.effort ?? effectiveModelID.isEmpty)
    }

    var body: some View {
        let results = ModelResults(models: availableModels, frequent: gateway.frequentModels, search: search)
        NavigationStack {
            List {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.red)
                }
                if search.isEmpty, let defaultLabel {
                    Section {
                        Button {
                            change(ModelChoice(model: "", effort: ""), closes: true)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(defaultLabel)
                                    Text(inheritedModel.flatMap { $0.isEmpty ? nil : "\(ModelName.short($0)) · shares prompt cache" }
                                        ?? "Uses this conversation's model · shares prompt cache")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if choice.model.isEmpty {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
                if search.isEmpty, takesEffort {
                    Section("Effort") {
                        Picker("Effort", selection: Binding { shown.effort.isEmpty ? "default" : shown.effort } set: { effort in
                            let value = effort == "default" && defaultLabel != nil ? "" : effort
                            change(ModelChoice(model: choice.model, effort: value), closes: false)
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
                if !results.frequent.isEmpty {
                    Section("Frequently used") {
                        ForEach(results.frequent) { model in row(model, showProvider: true) }
                    }
                }
                ForEach(results.sections, id: \.provider) { section in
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

    private func row(_ model: Model, showProvider: Bool = false) -> some View {
        Button {
            // The effort is the model's own, so a new model starts on its usual one.
            change(ModelChoice(model: model.id), closes: true)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(ModelName.short(model.id))
                        if showProvider, !ModelName.provider(model.id).isEmpty {
                            Text(ModelName.providerTitle(ModelName.provider(model.id)))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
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
        guard new != choice else {
            if closes { dismiss() }
            return
        }
        changing = new
        problem = nil
        Task {
            problem = await onChange(new)
            changing = nil
            if closes, problem == nil { dismiss() }
        }
    }
}
