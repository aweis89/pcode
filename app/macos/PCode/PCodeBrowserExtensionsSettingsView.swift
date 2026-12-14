import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings > Browser > Extensions: the on/off switch, and each profile's installed
/// extensions with install, enable, remove and Reveal in Finder.
struct PCodeBrowserExtensionsSettingsView: View {
    @ObservedObject var store: PCodeBrowserSettingsStore
    @StateObject private var model = PCodeBrowserExtensionsSettingsModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Enable browser extensions", isOn: Binding(
                get: { store.extensionsEnabled },
                set: { store.setExtensionsEnabled($0) }
            ))
            .toggleStyle(.checkbox)
            Text("Runs web extensions (unpacked folders, ZIPs or CRX files) in non-private tabs. Each one asks before it gets any permission or site access. The agent never sees what an extension fills in.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if #available(macOS 15.4, *) {
                if store.extensionsEnabled, let host = store.extensionHost as? PCodeBrowserExtensionHost {
                    list(host)
                }
            } else {
                Text("Requires macOS 15.4 or later.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            if let error = model.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: TaskKey(enabled: store.extensionsEnabled, profiles: store.profiles.map(\.id))) { await refresh() }
    }

    private struct TaskKey: Equatable {
        let enabled: Bool
        let profiles: [UUID]
    }

    private func refresh() async {
        guard #available(macOS 15.4, *), store.extensionsEnabled,
              let host = store.extensionHost as? PCodeBrowserExtensionHost else { return }
        await model.refresh(host: host, profiles: store.profiles.map(\.id))
    }

    @available(macOS 15.4, *)
    private func list(_ host: PCodeBrowserExtensionHost) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(store.profiles) { profile in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(profile.name)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Install from Folder, ZIP or CRX…") { install(host, profile.id) }
                            .controlSize(.small)
                            .disabled(model.busy)
                        Button {
                            reveal(host.profileFolder(profile.id), create: true)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .controlSize(.small)
                        .help("Reveal in Finder")
                    }
                    let entries = model.installed[profile.id] ?? []
                    if entries.isEmpty {
                        Text("No extensions")
                            .font(.callout)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 4)
                    }
                    ForEach(entries) { entry in row(entry, host, profile.id) }
                }
            }
        }
        .padding(.top, 4)
        // Answers given from the browser (a launch or runtime prompt) show up here too.
        .onReceive(host.decisions.$records.dropFirst()) { _ in Task { await refresh() } }
    }

    @available(macOS 15.4, *)
    private func row(_ entry: PCodeBrowserInstalledExtension, _ host: PCodeBrowserExtensionHost, _ profileID: UUID) -> some View {
        HStack(spacing: 8) {
            Group {
                if let icon = entry.icon {
                    Image(nsImage: icon).resizable()
                } else {
                    Image(systemName: "puzzlepiece.extension").resizable().scaledToFit().foregroundStyle(.secondary)
                }
            }
            .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(entry.name).font(.callout).lineLimit(1)
                    if let version = entry.version {
                        Text(version).font(.caption).foregroundStyle(.tertiary)
                    }
                }
                if let note = Self.note(entry.status) {
                    Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            Toggle("", isOn: Binding(
                get: { entry.enabled },
                set: { on in run { await host.setEnabled(on, id: entry.id, profileID: profileID, window: NSApp.keyWindow) } }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(model.busy || Self.failed(entry.status))
            .help(entry.enabled ? "Turn off" : "Turn on")
            Button { reveal(entry.url, create: false) } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.borderless)
                .help("Reveal in Finder")
            Button {
                run { try host.remove(entry.id, profileID: profileID) }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(model.busy)
            .help("Remove (moves it to the Trash)")
        }
        .padding(.horizontal, 4)
    }

    private static func note(_ status: PCodeBrowserInstalledExtension.Status) -> String? {
        switch status {
        case .allowed: nil
        case .waiting: "Waiting for your approval"
        case .refused: "Not allowed. Turn on to be asked again."
        case .failed(let message): "Can't load: \(message)"
        }
    }

    private static func failed(_ status: PCodeBrowserInstalledExtension.Status) -> Bool {
        if case .failed = status { return true }
        return false
    }

    @available(macOS 15.4, *)
    private func install(_ host: PCodeBrowserExtensionHost, _ profileID: UUID) {
        let panel = NSOpenPanel()
        panel.title = "Install Browser Extension"
        panel.message = "Choose an unpacked extension folder (with a manifest.json), a ZIP of one, or a .crx file."
        panel.prompt = "Install"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.folder, .zip] + [UTType(filenameExtension: "crx")].compactMap { $0 }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run { _ = try await host.install(from: url, profileID: profileID, window: NSApp.keyWindow) }
    }

    private func reveal(_ url: URL?, create: Bool) {
        guard let url else { return }
        if create {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// Runs a change, shows its error if any, and reloads the list.
    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        model.busy = true
        model.error = nil
        Task { @MainActor in
            do {
                try await work()
            } catch {
                model.error = error.localizedDescription
            }
            await refresh()
            model.busy = false
        }
    }
}

@MainActor
final class PCodeBrowserExtensionsSettingsModel: ObservableObject {
    @Published var installed: [UUID: [PCodeBrowserInstalledExtension]] = [:]
    @Published var busy = false
    @Published var error: String?

    @available(macOS 15.4, *)
    func refresh(host: PCodeBrowserExtensionHost, profiles: [UUID]) async {
        var next: [UUID: [PCodeBrowserInstalledExtension]] = [:]
        for id in profiles { next[id] = await host.installed(profileID: id) }
        installed = next
    }
}
