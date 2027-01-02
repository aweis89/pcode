import SwiftUI

/// Picks a project on the Mac and starts a session in it with a first message.
struct NewSessionView: View {
    /// One that didn't start, to change and try again.
    var failed: Launch?
    let onStart: (String) -> Void

    @Environment(Gateway.self) private var gateway
    @Environment(\.dismiss) private var dismiss
    @State private var voice = VoiceDraft()
    @AppStorage(SpeechSettingKey.cleanup) private var cleanup = true
    @State private var project = ""
    @State private var text: String
    @State private var files: [Attachment]
    @State private var isAttaching = false
    @State private var choice: ModelChoice
    @State private var settings: StartSettings
    /// What the Mac last said, and of which project and model.
    @State private var options: (asked: Asked, found: StartOptions?)?
    @State private var problem: String?

    private struct Asked: Equatable {
        let project: String
        let model: String
        let isConnected: Bool
    }

    private var asked: Asked {
        Asked(project: project, model: choice.model, isConnected: gateway.status == .connected)
    }

    /// Nil while those of another project or model are still on screen.
    private var currentOptions: StartOptions? { options?.asked == asked ? options?.found : nil }

    private var isAskingForModel: Bool {
        choice.model.isEmpty && gateway.hasStartOptions && !project.isEmpty
            && asked.isConnected && options?.asked != asked
    }

    init(
        failed: Launch? = nil,
        initialProject: String? = nil,
        initialText: String? = nil,
        onStart: @escaping (String) -> Void
    ) {
        self.failed = failed
        self.onStart = onStart
        if case .new(let project) = failed?.source {
            _project = State(initialValue: project.path)
        } else if let initialProject {
            _project = State(initialValue: initialProject)
        }
        _text = State(initialValue: failed?.text ?? initialText ?? "")
        _files = State(initialValue: failed?.files ?? [])
        _choice = State(initialValue: failed?.choice ?? ModelChoice())
        _settings = State(initialValue: failed?.settings ?? StartSettings())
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
                        ForEach(gateway.projectsBySpace) { project in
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
                    let shown = choice.filled(from: currentOptions)
                    ModelPill(title: "Model", choice: shown, isLoading: isAskingForModel) { new in
                        // Another effort alone leaves the model to the project.
                        let isSameModel = new.model == shown.model && !new.effort.isEmpty
                        choice = ModelChoice(model: isSameModel ? choice.model : new.model, effort: new.effort)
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
                if let found = options?.found {
                    StartSettingsSection(options: found, settings: $settings)
                        .disabled(voice.active || currentOptions == nil)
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
        .task(id: asked) {
            let asked = asked
            let found = await gateway.startOptions(project: asked.project, model: asked.model)
            if !Task.isCancelled { options = (asked, found) }
        }
        // An effort picked for one project's model may be one that another's can't run at.
        .onChange(of: project) { old, _ in
            if !old.isEmpty, choice.model.isEmpty { choice.effort = "" }
        }
        // A Home Screen shortcut can open this before the Mac has sent the projects.
        .onChange(of: gateway.projects, initial: true) { _, projects in
            if !project.isEmpty, !projects.contains(where: { $0.path == project }) {
                project = ""
            }
            suggestProject()
        }
        .onChange(of: gateway.isListCurrent) { suggestProject() }
    }

    /// Only once the sessions are here, as the Spaces come with them.
    private func suggestProject() {
        guard project.isEmpty, gateway.isListCurrent else { return }
        project = gateway.projectsBySpace.first?.path ?? ""
    }

    private func start() {
        guard let project = gateway.projects.first(where: { $0.path == project }) else { return }
        let launch = Launch(source: .new(project), text: text, files: files, choice: choice,
            options: currentOptions, settings: settings.payload(currentOptions))
        gateway.launch(launch, replacing: failed?.id)
        onStart(launch.id)
    }
}
