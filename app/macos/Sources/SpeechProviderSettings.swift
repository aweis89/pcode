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
        }
    }
}

/// The API key: kept in the Keychain, and tried with AssemblyAI before it is saved.
private struct AssemblyAIKeyRow: View {
    private enum Status: Equatable {
        case missing, saved, checking
        case failed(String)
    }

    private static let account = SpeechProvider.assemblyAI.rawValue
    private static let dashboard = URL(string: "https://www.assemblyai.com/dashboard/api-keys")!

    @State private var key = ""
    @State private var status = Status.missing
    @State private var isSaved = false
    @State private var check: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SettingLabel("API key", detail: detail, detailColor: detailColor)
                Spacer()
                if isSaved {
                    Button("Remove", role: .destructive, action: remove)
                } else {
                    Link("Get a Key", destination: Self.dashboard)
                }
            }
            if !isSaved {
                HStack {
                    SecureField("API key", text: $key, prompt: Text("Paste your AssemblyAI API key"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(save)
                    Button("Save", action: save).disabled(trimmed.isEmpty || status == .checking)
                }
            }
        }
        .onAppear(perform: load)
        .onDisappear { check?.cancel() }
    }

    private var trimmed: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var detail: String {
        switch status {
        case .missing: "Dictation needs a key from your AssemblyAI account."
        case .saved: "Saved in your Keychain."
        case .checking: "Checking the key…"
        case .failed(let reason): reason
        }
    }

    private var detailColor: Color {
        if case .failed = status { .red } else { .secondary }
    }

    private func load() {
        if case .found = SpeechPreferences.keys.read(Self.account) { isSaved = true }
        status = isSaved ? .saved : .missing
    }

    private func save() {
        let key = trimmed
        guard !key.isEmpty, status != .checking else { return }
        status = .checking
        check = Task {
            // Opening a session and dropping it costs nothing.
            let session = AssemblyAISession(settings: .init(key: key, preview: false))
            defer { Task { await session.cancel() } }
            do {
                try await session.open()
            } catch {
                guard !Task.isCancelled else { return }
                status = .failed(error.localizedDescription)
                return
            }
            guard !Task.isCancelled else { return }
            guard SpeechPreferences.keys.write(key, for: Self.account) else {
                status = .failed("The key works, but your Keychain didn't save it.")
                return
            }
            self.key = ""
            isSaved = true
            status = .saved
        }
    }

    private func remove() {
        SpeechPreferences.keys.delete(Self.account)
        isSaved = false
        status = .missing
    }
}
