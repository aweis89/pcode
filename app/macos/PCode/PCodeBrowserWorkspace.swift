import AppKit
import SwiftUI

/// Choosing a presentation never transfers control. Only Connect changes the RPC store.
@MainActor
extension PCodeWorkspace {
    var browserProjectPaths: [String] { projectGroups.map(\.path) }

    var browserProfileID: UUID? {
        get { UserDefaults.standard.string(forKey: "browser.lastProfile").flatMap(UUID.init(uuidString:)) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "browser.lastProfile") }
    }

    var displayedBrowserStore: PCodeInspectorBrowserStore {
        browserFocusStore ?? globalBrowserStore
    }

    func showBrowserTab(_ id: UUID, beside pane: PCodeSessionPane? = nil) {
        guard let entry = browserRegistry.entries.first(where: { $0.id == id }),
              entry.store.tabs.contains(where: { $0.id == id }) else { return }
        entry.store.selectTab(id)
        browserRegistry.touch(id)
        if let pane {
            if isGlobalBrowserPoppedOut && displayedBrowserStore === entry.store { dockGlobalBrowser() }
            openBrowser(for: pane)
            pane.browserPreviewID = entry.store === pane.browserStore ? nil : id
        } else {
            browserFocusStore = entry.store
            openGlobalBrowser()
        }
    }

    func popOutBrowserTab(_ id: UUID) {
        showBrowserTab(id)
        popOutGlobalBrowser()
    }

    func newSideTab(_ pane: PCodeSessionPane, profileID: UUID?) {
        if isGlobalBrowserPoppedOut && displayedBrowserStore === pane.browserStore { dockGlobalBrowser() }
        pane.browserStore.newTab(profileID: profileID)
        openBrowser(for: pane)
    }

    func newBrowserTab(projectPath: String?) {
        let profile = projectPath.map { globalBrowserStore.settings.defaultProfile(forProject: $0).id }
            ?? browserProfileID
        let tab = globalBrowserStore.newTab(profileID: profile)
        browserRegistry.assign(tab.id, projectPath: projectPath)
        browserFocusStore = nil
        openGlobalBrowser()
    }

    func reopenBrowserTab(_ id: UUID, profileID: UUID) {
        guard let entry = browserRegistry.entries.first(where: { $0.id == id }),
              globalBrowserStore.settings.profile(id: profileID) != nil else { return }
        // Don't pass a login fragment, credentials or token parameters to another identity.
        let url = URL(string: entry.tab.currentURLString).flatMap(PCodeBrowserHistory.key(for:))
            .flatMap { URL(string: $0) }
        let copy = globalBrowserStore.newTab(url: url, profileID: profileID)
        browserRegistry.assign(copy.id, projectPath: entry.projectPath)
        browserFocusStore = nil
        openGlobalBrowser()
    }

    func assignBrowserTab(_ id: UUID, projectPath: String?) {
        guard let entry = browserRegistry.entries.first(where: { $0.id == id }) else { return }
        browserRegistry.assign(id, projectPath: projectPath)
        guard let projectPath else { return }
        let profile = entry.store.settings.defaultProfile(forProject: projectPath)
        guard profile.id != entry.store.profile(for: entry.tab).id else { return }
        let alert = NSAlert()
        alert.messageText = "Keep browsing as \(entry.profileName)?"
        alert.informativeText = "This project uses \(profile.name). You can open a separate copy there without changing the original tab."
        alert.addButton(withTitle: "Keep Current Profile")
        alert.addButton(withTitle: "Open Copy as \(profile.name)")
        if alert.runModal() == .alertSecondButtonReturn { reopenBrowserTab(id, profileID: profile.id) }
    }

    func connectBrowserTab(_ id: UUID, to paneID: UUID?) {
        guard let entry = browserRegistry.entries.first(where: { $0.id == id }) else { return }
        let target = panes.first { $0.id == paneID }
        guard paneID == nil || target != nil else { return }
        let destination = target?.browserStore ?? globalBrowserStore
        guard destination !== entry.store else { return }
        let full = isGlobalBrowserFullWidth || (isGlobalBrowserPoppedOut && displayedBrowserStore === entry.store)
        guard entry.store.transferTab(id, to: destination, clearPauseState: true) != nil else {
            NSSound.beep()
            return
        }
        browserRegistry.assign(id, projectPath: entry.projectPath)
        browserRegistry.sync(workspace: self)
        if full {
            browserFocusStore = destination
        } else if let current = selectedPane {
            current.browserPreviewID = destination === current.browserStore ? nil : id
        }
    }
}

struct PCodeBrowserDestination: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry

    var body: some View {
        Button { workspace.openGlobalBrowser() } label: {
            HStack(spacing: 8) {
                Image(systemName: "globe")
                Text("Browser").fontWeight(.medium)
                Spacer()
                Text("\(registry.entries.count)").monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .help("Browse all tabs (⌥⌘G) · Find a tab (⌃⌘G)")
    }
}
