import SwiftUI

/// Who transcribes dictation on this device, and what that provider needs.
struct DictationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SpeechSettingKey.provider) private var provider = SpeechProvider.apple
    @AppStorage(SpeechSettingKey.livePreview) private var livePreview = true
    @AppStorage(SpeechSettingKey.cleanup) private var cleanup = true
    @State private var maxMinutes = SpeechLimit.saved()
    @State private var key = AssemblyAIKey()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Transcribe with", selection: $provider) {
                        ForEach(SpeechProvider.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Transcribe with")
                } footer: {
                    Text(privacy)
                }
                if provider == .assemblyAI {
                    keySection
                    Section {
                        Toggle("Show text while you talk", isOn: $livePreview)
                        Picker("Longest dictation", selection: $maxMinutes) {
                            ForEach(SpeechLimit.choices, id: \.self) { Text(SpeechLimit.label($0)).tag($0) }
                        }
                        .onChange(of: maxMinutes) {
                            UserDefaults.standard.set(maxMinutes, forKey: SpeechSettingKey.maxMinutes)
                        }
                    } footer: {
                        Text("AssemblyAI charges extra for text while you talk. At the longest length, dictation stops "
                            + "and keeps the text, so a microphone left on doesn't run up a bill.")
                    }
                }
                Section {
                    Toggle("Fix names and filler words", isOn: $cleanup)
                }
            }
            .navigationTitle("Dictation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear(perform: key.load)
            .onDisappear(perform: key.stop)
        }
    }

    private var keySection: some View {
        Section {
            if key.isSaved {
                Button("Remove API Key", role: .destructive, action: key.remove)
            } else {
                SecureField("API key", text: $key.entry, prompt: Text("Paste your AssemblyAI API key"))
                    .submitLabel(.done)
                    .onSubmit(key.save)
                Button("Save", action: key.save).disabled(!key.canSave)
                Link("Get a Key", destination: AssemblyAIKey.dashboard)
            }
        } header: {
            Text("API key")
        } footer: {
            Text(key.detail).foregroundStyle(key.hasFailed ? .red : .secondary)
        }
    }

    private var privacy: String {
        switch provider {
        case .apple:
            "Free and private: your voice stays on this device."
        case .assemblyAI:
            "More accurate, above all on developer terms. Your voice goes to AssemblyAI, which bills your account. It can "
                + "train its models on it unless you opt out on its site, which needs a paid plan."
        }
    }
}
