import AppKit
import SwiftUI

@MainActor
extension PCodeBrowserRegistry {
    /// Copy the browsing context, not the session connection or pin.
    func newTab(in destination: PCodeInspectorBrowserStore, inheritingFrom source: PCodeInspectorBrowserStore) {
        let opener = source.activeTab
        let entry = entries.first { $0.id == opener.id }
        // A newly opened tab may not be indexed yet. An explicit nil assignment,
        // on the other hand, must stay unrelated even inside a session.
        let project = entry.map { $0.projectPath } ?? source.projectPath
        let tab = destination.newTab(profileID: source.profile(for: opener).id)
        assign(tab.id, projectPath: project)
        move(tab.id, toFolder: entry?.folder)
    }
}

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

    func newContextualBrowserTab(beside pane: PCodeSessionPane? = nil) {
        if let pane {
            // A borrowed preview must not bring another session's profile into this pane.
            if isGlobalBrowserPoppedOut && displayedBrowserStore === pane.browserStore { dockGlobalBrowser() }
            browserRegistry.newTab(in: pane.browserStore, inheritingFrom: pane.browserStore)
            openBrowser(for: pane)
        } else {
            browserRegistry.newTab(in: globalBrowserStore, inheritingFrom: displayedBrowserStore)
            browserFocusStore = nil
            openGlobalBrowser()
        }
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
        browserRegistry.move(copy.id, toFolder: entry.folder)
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
