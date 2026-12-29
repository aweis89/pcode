import AppKit
import SwiftUI

/// Settings > Providers: what the profile has connected, the model new sessions start on, and
/// every other provider that could be connected, with subscriptions first.
struct ProvidersSettingsPane: View {
    static let tab = SettingsPane.providers.rawValue

    @ObservedObject var store: ProviderStore = .shared
    @ObservedObject var profiles: ProfileStore = .shared

    @State private var filter = ""

    private var profileID: UUID {
        profiles.profile(id: store.selectedProfileID)?.id ?? Profile.defaultID
    }

    var body: some View {
        let snapshot = store.snapshots[profileID]
        Form {
            if profiles.profiles.count > 1 { profileSection }
            if let snapshot {
                overview(snapshot)
                available(snapshot)
            } else {
                Section {
                    if let error = store.loadErrors[profileID] {
                        LabeledContent(error) {
                            Button("Try Again") { store.refresh(profileID) }
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Checking your providers…").foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task(id: profileID) { store.refresh(profileID) }
    }

    private var profileSection: some View {
        Section {
            Picker("Profile", selection: Binding(get: { profileID }, set: { store.selectedProfileID = $0 })) {
                ForEach(profiles.profiles) { Text($0.name).tag($0.id) }
            }
        } footer: {
            Text("Each profile keeps its own logins and keys.").settingsFooter()
        }
    }

    @ViewBuilder private func overview(_ snapshot: ProviderSnapshot) -> some View {
        Section {
            if snapshot.connected.isEmpty {
                Text("Nothing connected yet. Sign in with a plan you already pay for, or add an API key below.")
                    .foregroundStyle(.secondary)
            }
            rows(snapshot.connected)
        } header: {
            HStack {
                Text("Connected")
                Spacer()
                if store.loading.contains(profileID) {
                    ProgressView().controlSize(.mini)
                } else {
                    Button { store.refresh(profileID) } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Check again")
                        .accessibilityLabel("Check providers again")
                }
            }
        } footer: {
            if let error = store.loadErrors[profileID] { Text(error).settingsFooter(color: .red) }
        }
        if !snapshot.connected.isEmpty || snapshot.defaultModel != nil {
            Section {
                LabeledContent {
                    DefaultModelField(store: store, profileID: profileID)
                } label: {
                    SettingLabel("Default model", detail: "New sessions start on this model.")
                }
                .settingsAnchor("providers.defaultModel")
            } footer: {
                if let provider = snapshot.disconnectedDefault {
                    Text("\(provider.label) isn't connected, so new sessions can't use this model. "
                        + "Connect it or pick another.")
                        .settingsFooter(color: .orange)
                } else if snapshot.defaultModel == nil {
                    Text("Pick a model. Without one, new sessions only show a preview.")
                        .settingsFooter(color: .orange)
                }
            }
        }
    }

    @ViewBuilder private func available(_ snapshot: ProviderSnapshot) -> some View {
        let open = snapshot.providers.filter { !$0.connected }
        let subscriptions = open.filter { $0.kind == .subscription }
        if !subscriptions.isEmpty {
            Section {
                rows(subscriptions)
            } header: {
                Text("Use a plan you already have")
            } footer: {
                Text("Signs in through each provider's own login. Pcode never sees your password.").settingsFooter()
            }
        }
        let keyed = open.filter { $0.kind != .subscription }
        Section {
            ProviderSearchField(text: $filter)
                .settingsAnchor("providers.apiKeys")
            let shown = keyed.filter { $0.matches(filter) }
            if shown.isEmpty {
                Text("No matching provider").foregroundStyle(.secondary)
            }
            rows(shown)
        } header: {
            Text("API keys, cloud and local models")
        } footer: {
            Text("Keys are checked, then saved in this profile where only your account can read them. "
                + "Commands the agent runs can't see them.")
                .settingsFooter()
        }
    }

    private func rows(_ providers: [ProviderInfo]) -> some View {
        ForEach(providers) { provider in
            // The profile is part of the identity: a half-typed key must not follow a switch.
            ProviderRow(store: store, provider: provider, profileID: profileID)
                .id("\(profileID)-\(provider.id)")
                .settingsAnchor(SettingsSearch.Anchor.provider(provider.id))
        }
    }
}

/// Search field with a trailing clear button whenever text is non-empty.
struct ProviderSearchField: View {
    @Binding var text: String
    var prompt = "Find a provider"

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text, prompt: Text(prompt))
                .labelsHidden()
                .textFieldStyle(.plain)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
    }
}
