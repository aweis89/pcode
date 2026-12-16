import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings > Browser > Extensions. Browsing the catalog never enables extensions.
struct PCodeBrowserExtensionsSettingsView: View {
    @ObservedObject var store: PCodeBrowserSettingsStore
    @StateObject private var model = PCodeBrowserExtensionsSettingsModel()
    @State private var filter = PCodeBrowserExtensionPick.Filter.all

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Enable browser extensions", isOn: Binding(
                get: { store.extensionsEnabled },
                set: { store.setExtensionsEnabled($0) }
            ))
            .toggleStyle(.checkbox)
            Text("Runs web extensions (unpacked folders, ZIP, Firefox XPI or CRX files) in non-private tabs. Each one asks before it gets any permission or site access. Bitwarden uses its own protected browser and doesn’t need this switch.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if #available(macOS 15.4, *) {
                if store.extensionsEnabled, let host = store.extensionHost as? PCodeBrowserExtensionHost {
                    Divider()
                    list(host)
                }
                Divider()
                catalog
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

    private var catalog: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Popular picks").font(.headline)
            Picker("Compatibility", selection: $filter) {
                ForEach(PCodeBrowserExtensionPick.Filter.allCases, id: \.self) { category in
                    Text(category.rawValue).tag(category)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            Text("Results cover the listed versions on macOS 27.2.1, not every feature. For manual installs, save the listed XPI or ZIP from the publisher, enable extensions and choose Install… next to your profile.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(PCodeBrowserExtensionPick.picks(matching: filter)) { pick in
                Divider()
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: pick.symbol)
                        .foregroundStyle(.secondary)
                        .frame(width: 20)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(pick.name).font(.callout.weight(.semibold))
                            Spacer(minLength: 4)
                            Link(destination: pick.releases) {
                                Label(pick.releases.host == "addons.mozilla.org" ? "Firefox Add-ons" : "Releases", systemImage: "arrow.up.right.square")
                            }
                            .font(.callout)
                            .accessibilityLabel("\(pick.name) releases")
                        }
                        HStack(alignment: .firstTextBaseline) {
                            Label(pick.status.rawValue, systemImage: pick.status.symbol)
                                .foregroundStyle(pick.status.color)
                            Text(pick.purpose)
                        }
                        Text(pick.archive).textSelection(.enabled)
                        Text(pick.result ?? "Not tested in Pcode")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 6)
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
                        Button("Install…") { install(host, profile.id) }
                            .help("Install a folder, ZIP, XPI or CRX in \(profile.name)")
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
                        Text("No extensions installed in this profile")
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
        panel.message = "Choose a trusted extension folder, ZIP, Firefox XPI or CRX. Pcode does not verify publisher signatures."
        panel.prompt = "Install"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.folder, .zip] + [UTType(filenameExtension: "crx"), UTType(filenameExtension: "xpi")].compactMap { $0 }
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

/// Publisher links only. Keep probe results scoped to the exact build and behavior observed.
struct PCodeBrowserExtensionPick: Identifiable {
    enum Filter: String, CaseIterable {
        case all = "All", tested = "Tested", issues = "Known issues", untested = "Untested"

        var symbol: String {
            switch self {
            case .tested: return "checkmark.circle"
            case .issues: return "exclamationmark.triangle"
            default: return "questionmark.circle"
            }
        }

        var color: Color {
            switch self {
            case .tested: return .green
            case .issues: return .orange
            default: return .secondary
            }
        }
    }

    static func picks(matching filter: Filter) -> [Self] {
        all.filter { filter == .all || $0.status == filter }
    }

    var status: Filter = .untested
    let name: String
    let symbol: String
    let purpose: String
    let archive: String
    let releases: URL
    var result: String? = nil
    var id: String { name }

    static let all = [
        Self(status: .tested, name: "Bitwarden", symbol: "key", purpose: "Password manager",
             archive: "Set up with the blue shield or Passwords & Login",
             releases: URL(string: "https://github.com/bitwarden/clients/releases/tag/browser-v2026.11.1")!,
             result: "Firefox 2026.11.1: autofill and Touch ID tested in protected browsing. Don’t install the Chrome ZIP; sign-in failed."),
        Self(status: .tested, name: "Dark Reader", symbol: "moon", purpose: "Dark mode for websites",
             archive: "Firefox XPI · 4.9.137",
             releases: URL(string: "https://addons.mozilla.org/firefox/addon/darkreader/versions/")!,
             result: "Changed a light test page to dark mode."),
        Self(status: .issues, name: "uBlock Origin Lite", symbol: "shield", purpose: "Request blocking",
             archive: "Firefox XPI · 2026.1214.1444",
             releases: URL(string: "https://addons.mozilla.org/firefox/addon/ublock-origin-lite/versions/")!,
             result: "Sometimes missed the first request after installation. Blocked the test request on later reloads. Don’t rely on it for immediate protection."),
        Self(status: .tested, name: "Refined GitHub", symbol: "chevron.left.forwardslash.chevron.right", purpose: "GitHub enhancements",
             archive: "Firefox XPI · 26.12.12",
             releases: URL(string: "https://addons.mozilla.org/firefox/addon/refined-github-/versions/")!,
             result: "Linked an issue reference on a simulated GitHub issue page."),
        Self(status: .tested, name: "Tranquility Reader", symbol: "text.book.closed", purpose: "Distraction-free reading",
             archive: "Firefox XPI · 3.0.26",
             releases: URL(string: "https://addons.mozilla.org/firefox/addon/tranquility-1/versions/")!,
             result: "Kept the article and removed navigation on a test page."),
        Self(status: .issues, name: "uBlock Origin", symbol: "shield", purpose: "Ad and tracker blocking",
             archive: "Firefox and Chromium · 1.77.4",
             releases: URL(string: "https://github.com/gorhill/uBlock/releases/latest")!,
             result: "Firefox missed the test request. Chromium had script errors. Don’t rely on it for blocking."),
        Self(name: "SponsorBlock", symbol: "forward.end", purpose: "Skip sponsored video segments",
             archive: "ChromeExtension.zip",
             releases: URL(string: "https://github.com/ajayyy/SponsorBlock/releases/latest")!),
    ]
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
