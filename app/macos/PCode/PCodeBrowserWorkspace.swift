import AppKit
import SwiftUI

@MainActor
extension PCodeBrowserRegistry {
    /// Session tabs use the session default. Standalone tabs prefer the active space profile.
    @discardableResult
    func newTab(in destination: PCodeInspectorBrowserStore, inheritingFrom source: PCodeInspectorBrowserStore)
        -> PCodeBrowserTab {
        let opener = source.activeTab
        let entry = entries.first { $0.id == opener.id }
        let space = spaceID(for: destination) ?? activeSpaceID
        let sameSpace = !isGlobal(destination) || entry?.belongs(to: space) == true
        let profile = isGlobal(destination) ? (profileID(in: space) ?? source.profile(for: opener).id) : nil
        let tab = destination.newTab(profileID: profile)
        // A favourite's tab is no folder's member, and neither are its children.
        let folder = sameSpace && entry?.favoriteID == nil ? entry?.folder : nil
        move(tab.id, toFolder: folder)
        return tab
    }

    /// Every open tab as the `/browser` picker lists it for a session's browser store.
    func shareCandidates(
        for store: PCodeInspectorBrowserStore,
        sessionID: UUID,
        projectPath: String?,
        space: PCodeBrowserSpace? = nil
    ) -> [PCodeBrowserSharePicker.Candidate] {
        let order = PCodeBrowserTabOrder(sessionID: sessionID, projectPath: projectPath)
        let candidates = space.map { space in entries.filter { $0.belongs(to: space) } } ?? entries
        return candidates.map { entry in
            let here = entry.store === store
            return PCodeBrowserSharePicker.Candidate(
                id: entry.id,
                title: entry.title.isEmpty ? entry.tab.displayTitle : entry.title,
                url: entry.url,
                profileName: entry.profileName,
                sessionName: here ? nil : entry.sessionName,
                isHere: here,
                isShared: here && store.isAgentAllowed(entry.tab),
                priority: here ? 0 : order.priority(sessionID: entry.sessionID, projectPath: entry.projectPath))
        }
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

    /// Session stores can be reachable from overlapping Spaces, but the WKWebView
    /// can have only one parent. Route explicit reveals to the existing host.
    func otherBrowserOwner(of store: PCodeInspectorBrowserStore) -> PCodeWorkspace? {
        presentations.first { other in
            guard other !== self else { return false }
            if let space = browserRegistry.spaceID(for: store) { return other.activeSpaceID == space }
            if other.browserFocusStore === store || other.globalBrowserSplitStoreIDs.contains(store.storeID) {
                return true
            }
            let peeked = other.peek.target?.paneID.flatMap { id in other.panes.first { $0.id == id } }
            return [other.selectedPane, other.alongsidePane, other.terminalPane, peeked].contains { pane in
                guard let pane else { return false }
                return pane.browserStore === store || pane.browserPreviewID == store.activeTabID
            }
        }
    }

    func showBrowserTab(_ id: UUID, beside pane: PCodeSessionPane? = nil) {
        _ = revealBrowserTab(id, beside: pane)
    }

    private func revealBrowserTab(_ id: UUID, beside pane: PCodeSessionPane? = nil) -> PCodeWorkspace? {
        guard let entry = browserRegistry.entries.first(where: { $0.id == id }),
              entry.store.tabs.contains(where: { $0.id == id }) else { return nil }
        let host: PCodeWorkspace
        if let owner = otherBrowserOwner(of: entry.store) {
            PCodeWorkspaceController.focus(owner)
            host = owner
        } else if let space = browserRegistry.spaceID(for: entry.store), space != activeSpaceID {
            host = switchSpace(space)
        } else if let project = entry.projectPath, !activeSpace.includesProject(project) {
            host = revealProject(project)
        } else {
            host = self
        }
        host.presentBrowserEntry(entry, beside: host === self ? pane : nil)
        return host
    }

    private func presentBrowserEntry(_ entry: PCodeBrowserEntry, beside pane: PCodeSessionPane?) {
        let id = entry.id
        browserRegistry.selectTab(id, in: entry.store)
        if let pane {
            if isPoppedOutBrowserDisplaying(store: entry.store) || isPoppedOutBrowserDisplaying(tabID: id) {
                dockGlobalBrowser()
            }
            openBrowser(for: pane)
            pane.browserPreviewID = entry.store === pane.browserStore ? nil : id
        } else {
            if browserFocusStore !== entry.store { browserFocusStore = entry.store }
            openGlobalBrowser()
        }
    }

    /// The PiP window's return button: bring the tab on screen (switching away from sessions if
    /// need be) and its window forward, so WebKit has somewhere to put the video back.
    func returnFromPictureInPicture(_ tab: PCodeBrowserTab) {
        guard let entry = browserRegistry.entries.first(where: { $0.id == tab.id }) else { return }
        if !Self.isOnScreen(tab.loadedWebView) {
            // Back where it came from: a session's tab in that session's inspector.
            showBrowserTab(tab.id, beside: panes.first { $0.browserStore === entry.store })
        }
        NSApp.activate(ignoringOtherApps: true)
        (tab.loadedWebView?.window ?? window)?.makeKeyAndOrderFront(nil)
    }

    private static func isOnScreen(_ view: NSView?) -> Bool {
        guard let view, let window = view.window else { return false }
        return window.isVisible && !view.isHiddenOrHasHiddenAncestor
    }

    func switchBrowserSpace(_ id: UUID) {
        switchSpace(id)
    }

    /// The Space's store remembers its own selection even while no window shows it.
    /// Do not open the Browser surface just because the presentation changed.
    func applyBrowserSpaceSelection() {
        globalBrowserStore.configurePlaceholder(profileID: emptySpaceProfileID)
    }

    /// A space switch has no opener: don't borrow a login or folder from the previous space.
    func openEmptyBrowserSpace() {
        globalBrowserStore.newTab(profileID: emptySpaceProfileID)
        browserFocusStore = nil
        openGlobalBrowser()
    }

    var emptySpaceProfileID: UUID? { browserRegistry.profileID(in: activeSpaceID) ?? browserProfileID }

    /// A closed pinned tab reopens in place.
    func reopenPinnedBrowserTab(_ id: UUID) {
        guard let tab = browserRegistry.reopen(id) else { return }
        showRestoredBrowserTab(tab)
    }

    func openBrowserFavorite(_ id: UUID, newTab: Bool = false) {
        guard let entry = browserRegistry.open(favorite: id, newTab: newTab, in: activeSpaceID) else { return }
        // A shared favourite in an unpresented Space can follow the request.
        // Never pull it out of another window or disconnect it from a session.
        if entry.favoriteID != nil, browserRegistry.owningSpace(of: entry) == nil,
           let origin = browserRegistry.spaceID(for: entry.store), origin != activeSpaceID,
           otherBrowserOwner(of: entry.store) == nil {
            browserRegistry.move([entry.id], toSpace: activeSpaceID)
        }
        showBrowserTab(entry.id)
    }

    func restoreArchivedBrowserTab(_ id: UUID) {
        guard let tab = browserRegistry.restoreArchived(id) else { return }
        showRestoredBrowserTab(tab)
    }

    func showRestoredBrowserTab(_ tab: PCodeBrowserTab) {
        showBrowserTab(tab.id)
    }

    func popOutBrowserTab(_ id: UUID) {
        revealBrowserTab(id)?.popOutGlobalBrowser()
    }

    /// Opens `url` in a newly created tab, or asks its address bar to focus when creating a blank tab.
    static func configureNewBrowserTab(_ tab: PCodeBrowserTab, url: URL?) {
        if let url {
            tab.open(url)
        } else {
            tab.requestAddressFocus()
        }
    }

    /// A new tab in the context's profile and folder, loading `url` as a user load.
    func newContextualBrowserTab(beside pane: PCodeSessionPane? = nil, url: URL? = nil) {
        if let pane {
            // A borrowed preview must not bring another session's profile into this pane.
            if isPoppedOutBrowserDisplaying(store: pane.browserStore) { dockGlobalBrowser() }
            let tab = browserRegistry.newTab(in: pane.browserStore, inheritingFrom: pane.browserStore)
            Self.configureNewBrowserTab(tab, url: url)
            openBrowser(for: pane)
        } else {
            let tab = browserRegistry.newTab(in: globalBrowserStore, inheritingFrom: displayedBrowserStore)
            Self.configureNewBrowserTab(tab, url: url)
            browserFocusStore = nil
            openGlobalBrowser()
        }
    }

    func newBrowserTab(forProject projectPath: String, url: URL?) {
        let profile = globalBrowserStore.settings.defaultProfile(forProject: projectPath).id
        let tab = globalBrowserStore.newTab(profileID: profile)
        Self.configureNewBrowserTab(tab, url: url)
        browserFocusStore = nil
        openGlobalBrowser()
    }

    /// Opens an external web link (e.g. from `pcode open-url`) in Global Browser using
    /// `profileID`. The caller already resolved the destination presentation.
    @discardableResult
    func openExternalWebLink(_ url: URL, profileID: UUID) -> PCodeBrowserTab? {
        guard let tab = browserRegistry.openExternalLink(url, profileID: profileID, in: activeSpaceID) else {
            return nil
        }
        browserFocusStore = nil
        openGlobalBrowser()
        return tab
    }

    // MARK: ⌘T command palette

    /// Opens the palette in whichever window has the Browser in front: the popped-out
    /// window while it is key, else the main window.
    func showBrowserPalette(_ mode: PCodeBrowserPalette.Mode = .all) {
        // The window intercepts ⌘T before the page sees it. The regular palette
        // submits searches to registered tabs, never to an isolated profile.
        var vault: PCodeInspectorBrowserStore?
        if #available(macOS 15.4, *) { vault = PCodeBitwardenBrowser.shared.inlineStore(for: displayedBrowserStore.activeTab) }
        browserPalette = Self.routeBrowserPalette(mode, poppedOut: isPoppedOutBrowserKey, vault: vault)
    }

    static func routeBrowserPalette(_ mode: PCodeBrowserPalette.Mode, poppedOut: Bool,
                                    vault: PCodeInspectorBrowserStore?) -> PCodeBrowserPaletteRequest? {
        if let vault {
            if mode == .all { vault.newTab().requestAddressFocus() }
            return nil
        }
        return PCodeBrowserPaletteRequest(mode: mode, poppedOut: poppedOut)
    }

    /// Closes tabs from the Browser's sidebar. Stays in the active space (never jumping to
    /// another Space's tab) and opens the palette when the Browser has no tabs left.
    func closeBrowserTabs(_ ids: [UUID]) {
        let wanted = Set(ids)
        let shown = displayedBrowserStore
        let closedShown = shown.tabs.contains { wanted.contains($0.id) }
        for entry in browserRegistry.entries where wanted.contains(entry.id) { entry.store.closeTab(entry.id) }
        browserRegistry.refresh()
        let browserVisible = spaceLayout.visible.contains(.browser) || isGlobalBrowserPoppedOut
        if closedShown, browserVisible, Self.isEmptyBrowser(displayedBrowserStore) { showBrowserPalette() }
    }

    /// Only the blank tab a store puts in place of its last one.
    static func isEmptyBrowser(_ store: PCodeInspectorBrowserStore) -> Bool {
        store.tabs.count == 1 && store.tabs[0].isPristineBlank
    }

    func reopenBrowserTab(_ id: UUID, profileID: UUID) {
        guard let entry = browserRegistry.entries.first(where: { $0.id == id }),
              globalBrowserStore.settings.profile(id: profileID) != nil else { return }
        // Don't pass a login fragment, credentials or token parameters to another identity.
        let url = URL(string: entry.tab.currentURLString).flatMap(PCodeBrowserHistory.key(for:))
            .flatMap { URL(string: $0) }
        let copy = globalBrowserStore.newTab(url: url, profileID: profileID)
        browserRegistry.move(copy.id, toFolder: entry.folder)
        browserFocusStore = nil
        openGlobalBrowser()
    }

    // MARK: `/browser`: share a tab with a session

    /// Every open tab as the `/browser` picker lists it for `pane`.
    func browserShareCandidates(for pane: PCodeSessionPane) -> [PCodeBrowserSharePicker.Candidate] {
        browserRegistry.shareCandidates(for: pane.browserStore, sessionID: pane.id, projectPath: pane.projectPath,
                                        space: activeSpace)
    }

    /// Bare `/browser`: the open tabs in a picker; choosing one shares it in one step.
    func presentBrowserSharePicker(
        for pane: PCodeSessionPane,
        present: (PCodeNativeCommands.Presentation) -> Void,
        toast: @escaping (String) -> Void
    ) {
        guard let composer = pane.composer else { return }
        browserRegistry.sync(workspace: self)
        let list = composer.state.browserExternal.map(PCodeBrowserSharePicker.externalList)
            ?? PCodeBrowserSharePicker.list(browserShareCandidates(for: pane), status: composer.browserShareStatus)
        let picker = PCodePicker()
        picker.showLocal(list) { [weak self, weak pane] id, _ in
            guard let self, let pane, let choice = PCodeBrowserSharePicker.choice(for: id) else { return }
            MainActor.assumeIsolated { self.shareBrowser(choice, with: pane, toast: toast) }
        }
        present(.picker(title: "Browser", picker))
    }

    /// Put the chosen tab in `pane`'s browser, show it there, and turn agent control on.
    /// The toast reports the host's answer, never an optimistic guess.
    func shareBrowser(_ choice: PCodeBrowserSharePicker.Choice, with pane: PCodeSessionPane, toast: @escaping (String) -> Void) {
        guard let composer = pane.composer else { return }
        let id: UUID
        // A different client may have changed the browser while the picker was open.
        guard (choice == .disconnectExternal) == (composer.state.browserExternal != nil) else {
            return toast("Browser connection changed. Open /browser again.")
        }
        switch choice {
        case .disconnectExternal:
            composer.sendSessionCommand(PCodeBrowserSharePicker.disconnectExternalCommand)
            return toast(PCodeBrowserSharePicker.disconnectExternalMessage)
        case .stop:
            // Stop means the agent loses every tab in this pane now, whatever the host says.
            pane.browserStore.stopPaneSharing()
            composer.setBrowserPaneEnabled(false) { failure in
                toast(PCodeBrowserSharePicker.outcomeMessage(failure, title: "", enabling: false))
            }
            return
        case .shareNewTab:
            browserRegistry.newTab(in: pane.browserStore, inheritingFrom: pane.browserStore)
            id = pane.browserStore.activeTabID
        case .share(let tabID):
            id = tabID
            if !pane.browserStore.tabs.contains(where: { $0.id == tabID }) {
                // Don't pull a tab out of another pane only to refuse it.
                if let entry = browserRegistry.entries.first(where: { $0.id == tabID }) {
                    let profile = entry.store.profile(for: entry.tab)
                    guard profile.allowAgent else {
                        return toast(PCodeBrowserSharePicker.outcomeMessage(
                            "the \(profile.name) profile doesn't allow the agent.",
                            title: entry.tab.displayTitle, enabling: true))
                    }
                }
                connectBrowserTab(tabID, to: pane.id)
            }
        }
        guard let tab = pane.browserStore.tabs.first(where: { $0.id == id }) else {
            // `transferTab` refused: an agent or a handoff holds it elsewhere.
            return toast(PCodeBrowserSharePicker.outcomeMessage(
                "another session is using that tab.", title: "the tab", enabling: true))
        }
        if isGlobalBrowserPoppedOut && displayedBrowserStore === pane.browserStore { dockGlobalBrowser() }
        pane.browserStore.selectTab(id)
        browserRegistry.touch(id)
        openBrowser(for: pane)
        let title = tab.displayTitle
        // Picking the tab is the consent: the agent may use this tab, not just the pane.
        let profile = pane.browserStore.profile(for: tab)
        guard profile.allowAgent else {
            return toast(PCodeBrowserSharePicker.outcomeMessage(
                "the \(profile.name) profile doesn't allow the agent.", title: title, enabling: true))
        }
        let wasAllowed = pane.browserStore.isAgentAllowed(tab)
        let alreadyShared = wasAllowed && composer.state.browserPaneEnabled
        pane.browserStore.setAgentAllowed(true, for: tab)
        guard pane.browserStore.isAgentAllowed(tab) else {
            return toast(PCodeBrowserSharePicker.outcomeMessage(
                "this tab can't be handed to the agent right now.", title: title, enabling: true))
        }
        composer.setBrowserPaneEnabled(true) { [weak pane] failure in
            // A refused share must not leave a grant behind that a later toggle would honour.
            MainActor.assumeIsolated {
                if failure != nil, !wasAllowed, let store = pane?.browserStore, store.tab(withID: tab.id) === tab {
                    store.setAgentAllowed(false, for: tab)
                }
            }
            toast(PCodeBrowserSharePicker.outcomeMessage(
                failure, title: title, enabling: true, alreadyShared: alreadyShared))
        }
    }

    func connectBrowserTab(_ id: UUID, to paneID: UUID?) {
        guard let entry = browserRegistry.entries.first(where: { $0.id == id }) else { return }
        let target = panes.first { $0.id == paneID }
        guard paneID == nil || target != nil else { return }
        let destination = target?.browserStore ?? globalBrowserStore
        guard destination !== entry.store else { return }
        if let owner = otherBrowserOwner(of: entry.store) ?? otherBrowserOwner(of: destination) {
            PCodeWorkspaceController.focus(owner)
            return
        }
        let full = spaceLayout.visible.contains(.browser) || (isGlobalBrowserPoppedOut && displayedBrowserStore === entry.store)
        guard entry.store.transferTab(id, to: destination, clearPauseState: true) != nil else {
            NSSound.beep()
            return
        }
        browserRegistry.sync(workspace: self)
        if full {
            browserFocusStore = destination
        } else if let current = selectedPane {
            current.browserPreviewID = destination === current.browserStore ? nil : id
        }
    }
}
