import SwiftUI

/// What a new session would start with in a project on a model (`pcode.mobile_options`).
struct StartOptions: Decodable, Equatable {
    struct Context: Decodable, Equatable, ContextLimitRange {
        let limit: Int
        let minimum: Int
        let maximum: Int
    }

    /// The model asked about, or the project's own. Empty when it has none, and nil from an older pcode.
    var model: String?
    /// What it runs at. Empty when it takes none.
    var effort: String?
    /// Nil when the size of the model's window isn't known.
    let context: Context?
}

extension ModelChoice {
    /// With what the Mac uses for whatever wasn't picked.
    func filled(from options: StartOptions?) -> ModelChoice {
        ModelChoice(
            model: model.isEmpty ? options?.model ?? "" : model,
            effort: effort.isEmpty ? options?.effort ?? "" : effort)
    }
}

/// What was changed of it, and so is the new session's own. Nil follows the default.
struct StartSettings: Equatable {
    var contextLimit: Int?

    /// What to ask the Mac for. Without `options` only what was changed is known.
    func payload(_ options: StartOptions?) -> StartSettings {
        StartSettings(contextLimit: contextLimit.map { options?.context?.clamped($0) ?? $0 })
    }
}

/// The New Session form's rows for them, if there is anything to set.
struct StartSettingsSection: View {
    let options: StartOptions
    @Binding var settings: StartSettings

    var body: some View {
        if let context = options.context {
            Section("Settings") { limit(context) }
        }
    }

    private func limit(_ context: StartOptions.Context) -> some View {
        let value = settings.contextLimit.map(context.clamped) ?? context.limit
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Context limit")
                Spacer()
                if value != context.limit {
                    Button("Reset") { settings.contextLimit = nil }
                        .buttonStyle(.borderless).font(.footnote)
                        .accessibilityLabel("Reset context limit")
                }
                Text("\(StartOptions.Context.label(value)) of \(StartOptions.Context.label(context.maximum))")
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            // Snapped here, as `step:` draws a tick mark per step.
            Slider(
                value: Binding { Double(value) } set: {
                    let limit = context.snapped($0)
                    settings.contextLimit = limit == context.limit ? nil : limit
                },
                in: Double(context.minimum)...Double(context.maximum))
                .accessibilityLabel("Context limit")
                .accessibilityValue("\(StartOptions.Context.label(value)) tokens")
                .accessibilityIdentifier("context limit")
            Text("Older messages are summarized as the conversation nears this size.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
