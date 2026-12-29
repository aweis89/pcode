import SwiftUI

/// Picks a project on the Mac and starts a session in it with a first message.
struct NewSessionView: View {
    let onStart: (String) -> Void

    @Environment(Gateway.self) private var gateway
    @Environment(\.dismiss) private var dismiss
    @State private var voice = VoiceDraft()
    @AppStorage("PCodeSpeechCleanup") private var cleanup = true
    @State private var project = ""
    @State private var text = ""
    @State private var files: [Attachment] = []
    @State private var isAttaching = false
    @State private var choice = ModelChoice()
    @State private var isPicking = false
    @State private var isStarting = false
    @State private var problem: String?

    private var canStart: Bool {
        guard gateway.areProjectsCurrent, gateway.projects.contains(where: { $0.path == project }),
              !isStarting, !isAttaching else { return false }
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
                    ModelPill(title: "Model", choice: choice, isPicking: $isPicking)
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
                    if isStarting {
                        Label { Text("Starting on your Mac") } icon: { ProgressView() }
                    } else if let problem = voice.problem ?? problem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }
            }
            .disabled(isStarting)
            .navigationTitle("New Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Closing it now would lose the text if the start fails.
                    Button("Cancel") {
                        voice.cancel()
                        dismiss()
                    }.disabled(isStarting)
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
        .modelPicker(isPresented: $isPicking, choice: choice) { new in
            choice = new
            return nil
        }
        // A swipe would lose what was typed.
        .interactiveDismissDisabled(voice.active || isStarting || !text.isEmpty || !files.isEmpty)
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
        voice.problem = nil
        isStarting = true
        problem = nil
        Task {
            let reply = await gateway.start(text, attaching: files, in: project, on: choice)
            isStarting = false
            if let error = reply.error {
                problem = error
                // It is running, only without the message: show it, and keep the text.
                guard let session = reply.session else { return }
                gateway.drafts[gateway.key(session)] = text
                gateway.attachments[gateway.key(session)] = files
                gateway.problems[gateway.key(session)] = error
                onStart(session)
            } else if let session = reply.session {
                onStart(session)
            }
        }
    }
}
