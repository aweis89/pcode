import SwiftUI

/// Settings › Speech: who transcribes, and what that provider needs.
struct SpeechProviderSettings: View {
    @ObservedObject private var prefs = SpeechPreferences.shared

    var body: some View {
        Picker(selection: $prefs.provider) {
            ForEach(SpeechProvider.allCases) { Text($0.title).tag($0) }
        } label: {
            SettingLabel(
                "Transcribe with",
                detail: "Apple is free and private. AssemblyAI is more accurate, above all on developer terms, and bills "
                    + "your account for each dictation.")
        }
        .settingsAnchor("speech.provider")
        if prefs.provider == .assemblyAI {
            AssemblyAIKeyRow()
            Toggle(isOn: $prefs.livePreview) {
                SettingLabel(
                    "Show text while you talk",
                    detail: "AssemblyAI charges extra for this draft. Without it, the text appears when you stop.")
            }
            .settingsAnchor("speech.livePreview")
            Picker(selection: $prefs.maxMinutes) {
                ForEach(SpeechLimit.choices, id: \.self) { Text(SpeechLimit.label($0)).tag($0) }
            } label: {
                SettingLabel(
                    "Longest dictation",
                    detail: "Dictation stops here and keeps the text, so a microphone left on doesn't run up a bill.")
            }
            .settingsAnchor("speech.maxMinutes")
        }
    }
}

private struct AssemblyAIKeyRow: View {
    @State private var key = AssemblyAIKey()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SettingLabel("API key", detail: key.detail, detailColor: key.hasFailed ? .red : .secondary)
                Spacer()
                if key.isSaved {
                    Button("Remove", role: .destructive, action: key.remove)
                } else {
                    Link("Get a Key", destination: AssemblyAIKey.dashboard)
                }
            }
            if !key.isSaved {
                HStack {
                    SecureField("API key", text: $key.entry, prompt: Text("Paste your AssemblyAI API key"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(key.save)
                    Button("Save", action: key.save).disabled(!key.canSave)
                }
            }
        }
        .onAppear(perform: key.load)
        .onDisappear(perform: key.stop)
    }
}
