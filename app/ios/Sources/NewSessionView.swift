import SwiftUI

/// Picks a project on the Mac and starts a session in it with a first message.
struct NewSessionView: View {
    let onStart: (String) -> Void

    @Environment(Gateway.self) private var gateway
    @Environment(\.dismiss) private var dismiss
    @State private var project = ""
    @State private var text = ""
    @State private var files: [Attachment] = []
    @State private var isAttaching = false
    @State private var choice = ModelChoice()
    @State private var isPicking = false
    @State private var isStarting = false
    @State private var problem: String?

    private var canStart: Bool {
        !project.isEmpty && !isStarting && !isAttaching
            && !(files.isEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Project", selection: $project) {
                    ForEach(gateway.projects) { project in
                        VStack(alignment: .leading) {
                            Text(project.name)
                            Text(project.path).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(project.path)
                    }
                }
                .pickerStyle(.navigationLink)
                if !gateway.models.isEmpty {
                    ModelPill(title: "Model", choice: choice, isPicking: $isPicking)
                }
                Section {
                    TextField("What should it do?", text: $text, axis: .vertical)
                        .lineLimit(4...12)
                        .accessibilityIdentifier("first message")
                    if !files.isEmpty { AttachmentStrip(files: $files) }
                    AttachButton(files: $files, problem: $problem, isLoading: $isAttaching, showsTitle: true)
                } footer: {
                    if isStarting {
                        Label { Text("Starting on your Mac") } icon: { ProgressView() }
                    } else if let problem {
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
                    Button("Cancel") { dismiss() }.disabled(isStarting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start", action: start).disabled(!canStart)
                }
            }
        }
        .modelPicker(isPresented: $isPicking, choice: choice) { new in
            choice = new
            return nil
        }
        // A swipe would lose what was typed.
        .interactiveDismissDisabled(isStarting || !text.isEmpty || !files.isEmpty)
        .onAppear { if project.isEmpty { project = gateway.projects.first?.path ?? "" } }
    }

    private func start() {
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
