import SwiftUI

/// Picks a project on the Mac and starts a session in it with a first message.
struct NewSessionView: View {
    /// One that didn't start, to change and try again.
    var failed: Launch?
    let onStart: (String) -> Void

    @Environment(Gateway.self) private var gateway
    @Environment(\.dismiss) private var dismiss
    @State private var voice = VoiceDraft()
    @AppStorage("PCodeSpeechCleanup") private var cleanup = true
    @State private var project = ""
    @State private var text: String
    @State private var files: [Attachment]
    @State private var isAttaching = false
    @State private var choice: ModelChoice
    @State private var problem: String?

    init(failed: Launch? = nil, onStart: @escaping (String) -> Void) {
        self.failed = failed
        self.onStart = onStart
        if case .new(let project) = failed?.source { _project = State(initialValue: project.path) }
        _text = State(initialValue: failed?.text ?? "")
        _files = State(initialValue: failed?.files ?? [])
        _choice = State(initialValue: failed?.choice ?? ModelChoice())
        _problem = State(initialValue: failed?.problem)
    }

    private var canStart: Bool {
        guard gateway.areProjectsCurrent, gateway.projects.contains(where: { $0.path == project }),
              !isAttaching else { return false }
        if voice.active { return voice.listening }
        return !files.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let input = AttachmentInput(
            files: $files, problem: $problem, isLoading: $isAttaching, limit: gateway.uploadLimit)
        NavigationStack {
            Form {
                if case .failed = gateway.status {
                    Button("Reconnect to Mac") { gateway.retry() }
                } else if !gateway.areProjectsCurrent {
                    ProgressView("Connecting")
                } else if gateway.projects.isEmpty {
                    Text("Open a project in Pcode on your Mac first.")
                } else {
                    Picker("Project", selection: $project) {
                        if !gateway.projects.contains(where: { $0.path == project }) {
                            Text("Choose a project").tag("")
                        }
                        ForEach(gateway.projects) { project in
                            VStack(alignment: .leading) {
                                Text(project.name)
                                Text(project.path).font(.caption).foregroundStyle(.secondary)
                            }
                            .tag(project.path)
                        }
                    }
                    .pickerStyle(.navigationLink)
                    .disabled(voice.active)
                }
                if !gateway.models.isEmpty {
                    ModelPill(title: "Model", choice: choice) { new in
                        choice = new
                        return nil
                    }
                    .disabled(voice.active)
                }
                Section {
                    MessageField(placeholder: "What should it do?", text: Binding {
                        voice.preview(text)
                    } set: { if !voice.active { text = $0 } }, lines: 4...12, attachments: input)
                        .disabled(voice.active)
                        .accessibilityIdentifier("first message")
                    if !files.isEmpty { AttachmentStrip(files: $files) }
                    AttachButton(input: input, showsTitle: true)
                        .disabled(voice.active)
                    DictationControls(voice: voice, draft: $text, showsTitle: true)
                } footer: {
                    if let problem = voice.problem ?? problem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("New Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        voice.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(voice.active ? "Finish and Start" : "Start") {
                        if voice.active {
                            Task {
                                await voice.finish(cleanup: cleanup) { complete in
                                    text = voice.preview(text)
                                    if complete { start() }
                                }
                            }
                        } else { start() }
                    }.disabled(!canStart)
                }
            }
        }
        // A swipe would lose what was typed.
        .interactiveDismissDisabled(voice.active || !text.isEmpty || !files.isEmpty)
        // A Home Screen shortcut can open this before the Mac has sent the projects.
        .onChange(of: gateway.projects, initial: true) { _, projects in
            if project.isEmpty {
                project = projects.first?.path ?? ""
            } else if !projects.contains(where: { $0.path == project }) {
                project = ""
            }
        }
    }

    private func start() {
        guard let project = gateway.projects.first(where: { $0.path == project }) else { return }
        let launch = Launch(source: .new(project), text: text, files: files, choice: choice)
        gateway.launch(launch, replacing: failed?.id)
        onStart(launch.id)
    }
}
