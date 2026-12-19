import AppKit
import SwiftUI

/// Keep edits local until Save, including for a Space created from a project's menu.
struct PCodeSpaceDraft: Identifiable {
    var space: PCodeBrowserSpace
    let isNew: Bool
    var id: UUID { space.id }

    init(space: PCodeBrowserSpace? = nil) {
        self.space = space ?? PCodeBrowserSpace(name: "")
        isNew = space == nil
    }

    init(project: String) {
        self.init()
        space.projectScope = .explicit([project])
    }

    var name: String { space.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var icon: String {
        get { space.icon ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            space.icon = trimmed.isEmpty ? nil : trimmed
        }
    }

    mutating func setIncluded(_ included: Bool, path: String) {
        if included { space.projectScope.add(path) } else { space.projectScope.remove(path) }
    }
}

@MainActor
struct PCodeProjectSpaceMenu: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry
    @Binding var editor: PCodeSpaceDraft?
    let path: String

    var body: some View {
        let others = registry.spaces.filter { $0.id != workspace.activeSpaceID }
        Menu("Add to Space") {
            ForEach(others) { space in
                let included = space.includesProject(path)
                Button { workspace.addProject(path, toSpace: space.id) } label: {
                    Label(space.name, systemImage: included ? "checkmark" : "plus")
                }.disabled(included)
            }
            Divider()
            Button("New Space…") { editor = PCodeSpaceDraft(project: path) }
        }
        if !others.isEmpty {
            Menu("Move to Space") {
                ForEach(others) { space in
                    Button(space.name) { workspace.moveProject(path, toSpace: space.id) }
                }
            }
        }
        Button("Remove from This Space") { workspace.removeProjectFromSpace(path) }
    }
}

@MainActor
struct PCodeSpaceEditor: View {
    @ObservedObject var workspace: PCodeWorkspace
    @State var draft: PCodeSpaceDraft
    @ObservedObject private var profiles = PCodeProfileStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.isNew ? "New Space" : "Edit Space").font(.headline)
            HStack {
                TextField("Space name", text: $draft.space.name)
                TextField("Emoji or SF Symbol", text: $draft.icon).frame(width: 145)
                Picker("Colour", selection: $draft.space.color) {
                    Text("Automatic").tag(PCodeBrowserSpaceColor?.none)
                    ForEach(PCodeBrowserSpaceColor.allCases) { color in
                        Text(color.label).tag(Optional(color))
                    }
                }.frame(width: 160)
            }
            Picker("Profile for new browser tabs", selection: $draft.space.profileID) {
                Text("Same as the Current Tab").tag(UUID?.none)
                ForEach(workspace.globalBrowserStore.settings.profiles) { profile in
                    Text(profile.name).tag(Optional(profile.id))
                }
            }
            Divider()
            HStack {
                Text("Projects").font(.headline)
                Spacer()
                Button("All Projects") { draft.space.projectScope = .all }
                Button("Clear Selection") { draft.space.projectScope = .explicit([]) }
            }
            Text(draft.space.projectScope.includesAll
                 ? "Includes new projects automatically. Uncheck a project to exclude it, or clear the selection to choose individual projects and rules."
                 : "Choose projects or include matches automatically. Unchecking a match excludes it. Rules don’t change sign-ins.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if !draft.space.projectScope.includesAll { rules; Divider() }
                    ForEach(workspace.allProjectGroups) { group in
                        Toggle(isOn: Binding(
                            get: { draft.space.includesProject(group.path) },
                            set: { draft.setIncluded($0, path: group.path) }
                        )) {
                            HStack {
                                Text(group.name).lineLimit(1)
                                Spacer()
                                Text(profiles.profile(forProject: group.path).name).foregroundStyle(.secondary)
                            }
                            Text(PCodeProfilesConfig.abbreviatedPath(group.path))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }.help(group.path)
                    }
                }.padding(8)
            }
            .frame(height: 275)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft.isNew ? "Create" : "Save", action: save)
                    .keyboardShortcut(.defaultAction).disabled(draft.name.isEmpty)
            }
        }
        .padding(20).frame(width: 540)
    }

    @ViewBuilder private var rules: some View {
        Text("Include projects by profile").font(.subheadline.bold())
        ForEach(profiles.profiles) { profile in
            Toggle(profile.name, isOn: Binding(
                get: { draft.space.projectScope.profileIDs.contains(profile.id) },
                set: { include in
                    if include { draft.space.projectScope.profileIDs.insert(profile.id) }
                    else { draft.space.projectScope.profileIDs.remove(profile.id) }
                }))
        }
        ForEach(draft.space.projectScope.directories.sorted(), id: \.self) { directory in
            HStack {
                Text(PCodeProfilesConfig.abbreviatedPath(directory)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button { draft.space.projectScope.directories.remove(directory) } label: {
                    Image(systemName: "minus.circle")
                }.buttonStyle(.plain).accessibilityLabel("Remove directory rule: \(directory)")
            }
        }
        Button("Include Projects Under Directory…") {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = true
            if panel.runModal() == .OK { draft.space.projectScope.directories.formUnion(panel.urls.map(\.path)) }
        }
    }

    private func save() {
        let registry = workspace.browserRegistry
        let space = draft.space
        let id: UUID
        if draft.isNew {
            id = registry.addSpace(name: draft.name, icon: space.icon, color: space.color, profileID: space.profileID).id
        } else {
            id = space.id
            registry.updateSpace(id) {
                $0.name = draft.name
                $0.icon = space.icon
                $0.color = space.color
                $0.profileID = space.profileID
            }
        }
        workspace.updateProjectScope(space.projectScope, in: id)
        dismiss()
        if draft.isNew { workspace.switchSpace(id) }
    }
}
