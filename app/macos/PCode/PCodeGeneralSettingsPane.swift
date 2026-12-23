import AppKit
import SwiftUI

/// Settings › General: session defaults, the global Conductor, model access to this
/// app, and keeping the Mac awake.
struct PCodeGeneralSettingsPane: View {
    @ObservedObject private var modelAccess: PCodeModelAccess = .shared
    @ObservedObject private var keepAwake: PCodeKeepAwake = .shared
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    @ObservedObject private var taskBoard = PCodeTaskBoardVisibility.shared

    @State private var sandboxDefaultOn: Bool = PCodeSandboxState.fromPreferences().defaultEnabled
    @State private var doneAfterDays: Int = PCodeHistoryStore.savedDoneAfterDays
    @State private var conductorModel: String = PCodeConductor.loadModel()
    @State private var conductorEffort: String = PCodeConductor.loadEffort()
    @State private var conductorProfileID: UUID = PCodeConductor.loadProfileID()
    @State private var conductorModelChoices: [String] = []

    var body: some View {
        Form {
            Section("Sessions") {
                Toggle(isOn: sandboxBinding) {
                    PCodeSettingLabel(
                        "Sandbox new sessions",
                        detail: "Limits what agents' commands can write to the repo, caches and temp, and "
                            + "hides credential files. Your default for every project (a repository can't "
                            + "change it); each session can switch it in the composer toolbar.")
                }
                .settingsAnchor("general.sandbox")
                Toggle(isOn: Binding(get: { taskBoard.enabled }, set: { taskBoard.set($0) })) {
                    PCodeSettingLabel(
                        "Show the Task Board",
                        detail: PCodeShortcutAction.toggleBoard.help("The board") + ", its Backlog section in the sidebar, and /todo.")
                }
                .settingsAnchor("general.taskBoard")
                Picker(selection: $doneAfterDays) {
                    ForEach(PCodeSessionDone.quietDayOptions, id: \.self) { days in
                        Text(PCodeSessionDone.title(quietDays: days)).tag(days)
                    }
                } label: {
                    PCodeSettingLabel(
                        "Move to Done after",
                        detail: "How long a session goes without activity before the sidebar's To Do view "
                            + "counts it as done.")
                }
                .settingsAnchor("general.doneAfter")
                .onChange(of: doneAfterDays) { _, next in
                    PCodeHistoryStore.saveDoneAfterDays(
                        next, open: PCodeWorkspaceController.existing?.workspace.resources.sessionHistory)
                }
            }

            Section {
                LabeledContent("Model") {
                    PCodeSettingsComboBox(
                        help: "Pick a Conductor model",
                        showsMenu: !conductorModelChoices.isEmpty
                    ) {
                        TextField("Model", text: $conductorModel, prompt: Text("Default session model"))
                            .labelsHidden()
                            .onSubmit { saveConductorModel(conductorModel) }
                    } choices: {
                        conductorModelChoiceButtons
                    }
                    .frame(minWidth: 200, maxWidth: 280)
                }
                .settingsAnchor("general.conductorModel")
                Picker("Effort", selection: $conductorEffort) {
                    Text("Default").tag("default")
                    Text("Low").tag("low")
                    Text("Medium").tag("medium")
                    Text("High").tag("high")
                    Text("XHigh").tag("xhigh")
                }
                .settingsAnchor("general.conductorEffort")
                .onChange(of: conductorEffort) { _, next in
                    PCodeConductor.saveEffort(next)
                    PCodeWorkspaceController.existing?.workspace.applyConductorDefaults(effort: next)
                }
                if profileStore.profiles.count > 1 {
                    Picker("Profile", selection: $conductorProfileID) {
                        ForEach(profileStore.profiles) { profile in
                            Text(profile.name).tag(profile.id)
                        }
                    }
                    .onChange(of: conductorProfileID) { _, next in
                        PCodeConductor.saveProfileID(next)
                        conductorModelChoices = Self.modelChoices(profileID: next)
                        PCodeWorkspaceController.existing?.workspace.setConductorProfile(next)
                    }
                }
            } header: {
                Text("Conductor")
            } footer: {
                Text(
                    PCodeShortcutAction.toggleConductor.help("The global Conductor") + " keeps its own model and effort, separate from project "
                        + "sessions. Now: \(PCodeConductor.shortSummary).")
                    .settingsFooter()
            }

            Section {
                Picker(selection: $modelAccess.mode) {
                    ForEach(PCodeModelAccess.Mode.allCases) { option in
                        Text(option.label).tag(option)
                    }
                } label: {
                    PCodeSettingLabel(
                        "Model access to Pcode",
                        detail: modelAccessCaption,
                        detailColor: modelAccessDetailColor)
                }
                .settingsAnchor("general.modelAccess")
            } header: {
                Text("Automation")
            } footer: {
                Text(
                    "Model access opens this Pcode app itself, with your real sessions, to models. It is not "
                        + "a sandbox: to let agents test other apps on a hidden display, use Agents › GUI "
                        + "Sandbox; to limit what their commands can write, use Sandbox new sessions above.")
                    .settingsFooter()
            }

            Section {
                Picker("Keep Mac awake", selection: $keepAwake.mode) {
                    ForEach(PCodeKeepAwake.Mode.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .settingsAnchor("general.keepAwake")
                Toggle("Only while plugged in", isOn: $keepAwake.onlyOnACPower)
                    .disabled(keepAwake.mode == .off)
                    .settingsAnchor("general.keepAwakeOnAC")
            } header: {
                Text("Power")
            } footer: {
                Text(keepAwake.statusCaption)
                    .settingsFooter(color: keepAwake.problem == nil ? .secondary : .red)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
    }

    private var sandboxBinding: Binding<Bool> {
        Binding(
            get: { sandboxDefaultOn },
            set: { newValue in
                sandboxDefaultOn = newValue
                PCodePreferences.set("sandbox", value: newValue ? "on" : "off")
            })
    }

    @ViewBuilder private var conductorModelChoiceButtons: some View {
        Button("Use Default Session Model") {
            conductorModel = ""
            saveConductorModel("")
        }
        Divider()
        ForEach(conductorModelChoices, id: \.self) { choice in
            Button(choice) {
                conductorModel = choice
                saveConductorModel(choice)
            }
        }
    }

    private var modelAccessCaption: String {
        if let problem = modelAccess.problem { return problem }
        switch modelAccess.mode {
        case .off:
            return "Lets models in pcode sessions see this app's windows, without Screen Recording permission."
        case .view:
            return "Models can snapshot every Pcode window, including other sessions, and read their "
                + "layout and terminal text."
        case .full:
            return "Models can also type, click and choose menu items in this app, in any session. "
                + "For debugging Pcode."
        }
    }

    /// Red for a problem, orange while models can drive the app, else secondary.
    private var modelAccessDetailColor: Color {
        if modelAccess.problem != nil { return .red }
        return modelAccess.mode == .full ? .orange : .secondary
    }

    private func reload() {
        keepAwake.start()
        keepAwake.refreshPowerSource()
        sandboxDefaultOn = PCodeSandboxState.fromPreferences().defaultEnabled
        doneAfterDays = PCodeHistoryStore.savedDoneAfterDays
        conductorModel = PCodeConductor.loadModel()
        conductorEffort = PCodeConductor.loadEffort()
        profileStore.reload()
        let loadedProfile = PCodeConductor.loadProfileID()
        conductorProfileID = profileStore.profile(id: loadedProfile)?.id ?? PCodeProfile.defaultID
        conductorModelChoices = Self.modelChoices(profileID: conductorProfileID)
        taskBoard.reload()
    }

    private func saveConductorModel(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        conductorModel = trimmed
        PCodeConductor.saveModel(trimmed)
        if !trimmed.isEmpty {
            PCodeWorkspaceController.existing?.workspace.applyConductorDefaults(model: trimmed)
        }
    }

    private static func modelChoices(profileID: UUID) -> [String] {
        PCodeCatalogStore().catalog(workspace: PCodeConductor.directoryPath(profileID: profileID))
            .snapshot.models.filter { !$0.hasPrefix("team:") }
    }
}

extension View {
    /// Section-footer text: small, secondary and wrapping.
    func settingsFooter(color: Color = .secondary) -> some View {
        font(.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}
