import SwiftUI

/// What a new session would start with in a project on a model (`pcode.mobile_options`).
struct StartOptions: Decodable, Equatable {
    struct Context: Decodable, Equatable, ContextLimitRange {
        let limit: Int
        let minimum: Int
        let maximum: Int
    }

    let sandbox: Bool
    /// Nil when the size of the model's window isn't known.
    let context: Context?
}

/// What was changed of it, and so is the new session's own. Nil follows the default.
struct StartSettings: Equatable {
    var contextLimit: Int?
    var sandbox: Bool?

    /// What to ask the Mac for. A sandbox that is on by default goes along too: a session must not
    /// run without the one that was on screen. One that is off doesn't, so the Mac's own word
    /// counts if it has been turned on since.
    func payload(_ options: StartOptions?) -> StartSettings {
        StartSettings(
            contextLimit: contextLimit.map { options?.context?.clamped($0) ?? $0 },
            sandbox: sandbox ?? (options?.sandbox == true ? true : nil))
    }
}

/// The New Session form's rows for both.
struct StartSettingsSection: View {
    let options: StartOptions
    @Binding var settings: StartSettings

    private var sandbox: Bool { settings.sandbox ?? options.sandbox }

    var body: some View {
        Section("Settings") {
            if let context = options.context { limit(context) }
            Toggle(isOn: Binding { sandbox } set: { settings.sandbox = $0 == options.sandbox ? nil : $0 }) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sandbox")
                    Text(sandbox
                        ? "Writes only to the project, caches and temporary files. Can't read credential files."
                        : "Commands and file changes have full access to your Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("sandbox")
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
