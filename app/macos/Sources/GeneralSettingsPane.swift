import Combine
import AppKit
import SwiftUI

/// Settings › General: session defaults, the global Conductor, model access to this
/// app, and keeping the Mac awake.
struct GeneralSettingsPane: View {
    @ObservedObject private var modelAccess: ModelAccess = .shared
    @ObservedObject private var keepAwake: KeepAwake = .shared
    @ObservedObject private var profileStore = ProfileStore.shared

    @State private var sandboxDefaultOn: Bool = SandboxState.fromPreferences().defaultEnabled
    @State private var doneAfterDays: Int = HistoryStore.savedDoneAfterDays
    @AppStorage(HistoryStore.doneWhenDeliveredKey) private var doneWhenDelivered = false
    @AppStorage(HistoryStore.doneAfterReadingKey) private var doneAfterReading = false
    @State private var menuBarItem: Bool = StatusMenu.isEnabled
    @State private var conductorModel: String = Conductor.loadModel()
    @State private var savedConductorModel: String = Conductor.loadModel()
    @FocusState private var conductorModelFocused: Bool
    @State private var conductorEffort: String = Conductor.loadEffort()
    @State private var conductorProfileID: UUID = Conductor.loadProfileID()
    @State private var conductorModelChoices: [String] = []

    var body: some View {
        Form {
            Section("Sessions") {
                Toggle(isOn: sandboxBinding) {
                    SettingLabel(
                        "Sandbox new sessions",
                        detail: "Limits what agents' commands can write to the repo, caches and temp, and "
                            + "hides credential files. Your default for every project (a repository can't "
                            + "change it); each session can switch it in the composer toolbar.")
                }
                .settingsAnchor("general.sandbox")
                Toggle(isOn: $menuBarItem) {
                    SettingLabel(
                        "Show in menu bar",
                        detail: "What is running and what needs you, with approvals and replies, from any app.")
                }
                .settingsAnchor("general.menuBar")
                .onChange(of: menuBarItem) { _, shown in StatusMenu.isEnabled = shown }
                Picker(selection: $doneAfterDays) {
                    ForEach(SessionDone.quietDayOptions, id: \.self) { days in
                        Text(SessionDone.title(quietDays: days)).tag(days)
                    }
                } label: {
                    SettingLabel(
                        "Move to Done after",
                        detail: "How long a session goes without activity before To Do counts it as done. "
                            + "Unread replies, questions and unfinished changes stay. Never keeps all of them "
                            + "until you mark them.")
                }
                .settingsAnchor("general.doneAfter")
                // The sidebar's menu and phones change it too.
                .onReceive(WorkspaceController.existing?.workspace.resources.sessionHistory.$doneAfterDays
                    .eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) { doneAfterDays = $0 }
                .onChange(of: doneAfterDays) { _, next in
                    HistoryStore.saveDoneAfterDays(
                        next, open: WorkspaceController.existing?.workspace.resources.sessionHistory)
                }
                Toggle(isOn: $doneWhenDelivered) {
                    SettingLabel(
                        "Mark done when delivered",
                        detail: "Moves a session to Done once its change is verified as delivered, such as "
                            + "a merged pull request, even if you haven't read the reply.")
                }
                .settingsAnchor("general.doneWhenDelivered")
                Toggle(isOn: $doneAfterReading) {
                    SettingLabel(
                        "Mark done after reading",
                        detail: "Moves a session to Done when you read its unread reply and then switch to "
                            + "another session. Pinned sessions, drafts and anything that needs you stay.")
                }
                .settingsAnchor("general.doneAfterReading")
            }

            Section {
                LabeledContent("Model") {
                    SettingsComboBox(
                        help: "Pick a Conductor model",
                        showsMenu: !conductorModelChoices.isEmpty
                    ) {
                        TextField("Model", text: $conductorModel, prompt: Text("Default session model"))
                            .labelsHidden()
                            .focused($conductorModelFocused)
                            .onSubmit { commitConductorModel() }
                            .onChange(of: conductorModelFocused) { _, focused in
                                if !focused { commitConductorModel() }
                            }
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
                    Conductor.saveEffort(next)
                    WorkspaceController.existing?.workspace.applyConductorDefaults(effort: next)
                }
                if profileStore.profiles.count > 1 {
                    Picker("Profile", selection: $conductorProfileID) {
                        ForEach(profileStore.profiles) { profile in
                            Text(profile.name).tag(profile.id)
                        }
                    }
                    .settingsAnchor("general.conductorProfile")
                    .onChange(of: conductorProfileID) { _, next in
                        Conductor.saveProfileID(next)
                        conductorModelChoices = Self.modelChoices(profileID: next)
                        WorkspaceController.existing?.workspace.setConductorProfile(next)
                    }
                }
            } header: {
                Text("Conductor")
            } footer: {
                Text(
                    ShortcutAction.toggleConductor.help("The global Conductor") + " keeps its own model and effort, separate from project "
                        + "sessions. Now: \(Conductor.shortSummary).")
                    .settingsFooter()
            }

            Section {
                Picker(selection: $modelAccess.mode) {
                    ForEach(ModelAccess.Mode.allCases) { option in
                        Text(option.label).tag(option)
                    }
                } label: {
                    SettingLabel(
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
                    ForEach(KeepAwake.Mode.allCases) { option in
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

            Section {
                SettingsResetRow(
                    title: "Reset general settings",
                    detail: "Return session, Conductor, automation, and power settings to their defaults.",
                    disabled: isAtDefaults,
                    action: resetDefaults
                )
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .onDisappear { commitConductorModel() }
        .onReceive(NotificationCenter.default.publisher(for: SettingsChanges.didReset)) { _ in reload() }
    }

    private var sandboxBinding: Binding<Bool> {
        Binding(
            get: { sandboxDefaultOn },
            set: { newValue in
                sandboxDefaultOn = newValue
                Preferences.set("sandbox", value: newValue ? "on" : "off")
            })
    }

    @ViewBuilder private var conductorModelChoiceButtons: some View {
        Button("Use Default Session Model") {
            conductorModel = ""
            commitConductorModel()
        }
        Divider()
        ForEach(conductorModelChoices, id: \.self) { choice in
            Button(choice) {
                conductorModel = choice
                commitConductorModel()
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

    private var isAtDefaults: Bool {
        sandboxDefaultOn == SandboxState.fromPreferences([:]).defaultEnabled
            && menuBarItem == true
            && doneAfterDays == SessionDone.defaultQuietDays
            && !doneWhenDelivered
            && !doneAfterReading
            && conductorModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && conductorEffort == "default"
            && conductorProfileID == Profile.defaultID
            && modelAccess.mode == .off
            && keepAwake.mode == .whileWorking
            && keepAwake.onlyOnACPower
    }

    private func reload() {
        keepAwake.start()
        keepAwake.refreshPowerSource()
        menuBarItem = StatusMenu.isEnabled
        sandboxDefaultOn = SandboxState.fromPreferences().defaultEnabled
        doneAfterDays = HistoryStore.savedDoneAfterDays
        let loadedModel = Conductor.loadModel()
        conductorModel = loadedModel
        savedConductorModel = loadedModel
        conductorEffort = Conductor.loadEffort()
        profileStore.reload()
        let loadedProfile = Conductor.loadProfileID()
        conductorProfileID = profileStore.profile(id: loadedProfile)?.id ?? Profile.defaultID
        conductorModelChoices = Self.modelChoices(profileID: conductorProfileID)
    }

    /// Returns the trimmed model to persist when `draft` differs from `lastSaved`, or `nil` if unchanged.
    static func normalizedConductorModelEdit(draft: String, lastSaved: String) -> String? {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != lastSaved else { return nil }
        return trimmed
    }

    private func commitConductorModel() {
        let trimmed = conductorModel.trimmingCharacters(in: .whitespacesAndNewlines)
        conductorModel = trimmed
        guard let next = Self.normalizedConductorModelEdit(draft: trimmed, lastSaved: savedConductorModel) else {
            return
        }
        savedConductorModel = next
        Conductor.saveModel(next)
        WorkspaceController.existing?.workspace.applyConductorDefaults(model: next)
    }

    private func resetDefaults() {
        let defaultSandbox = SandboxState.fromPreferences([:]).defaultEnabled
        if sandboxDefaultOn != defaultSandbox {
            sandboxDefaultOn = defaultSandbox
            Preferences.set("sandbox", value: nil)
        }
        if !menuBarItem {
            menuBarItem = true
            StatusMenu.isEnabled = true
        }
        if doneAfterDays != SessionDone.defaultQuietDays {
            doneAfterDays = SessionDone.defaultQuietDays
            HistoryStore.saveDoneAfterDays(
                SessionDone.defaultQuietDays,
                open: WorkspaceController.existing?.workspace.resources.sessionHistory)
        }
        doneWhenDelivered = false
        doneAfterReading = false
        conductorModelFocused = false
        conductorModel = ""
        commitConductorModel()
        if conductorEffort != "default" {
            conductorEffort = "default"
            Conductor.saveEffort("default")
            WorkspaceController.existing?.workspace.applyConductorDefaults(effort: "default")
        }
        if conductorProfileID != Profile.defaultID {
            conductorProfileID = Profile.defaultID
            Conductor.saveProfileID(Profile.defaultID)
            conductorModelChoices = Self.modelChoices(profileID: Profile.defaultID)
            WorkspaceController.existing?.workspace.setConductorProfile(Profile.defaultID)
        }
        if modelAccess.mode != .off {
            modelAccess.mode = .off
        }
        if keepAwake.mode != .whileWorking {
            keepAwake.mode = .whileWorking
        }
        if !keepAwake.onlyOnACPower {
            keepAwake.onlyOnACPower = true
        }
    }

    private static func modelChoices(profileID: UUID) -> [String] {
        CatalogStore().catalog(workspace: Conductor.directoryPath(profileID: profileID))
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
