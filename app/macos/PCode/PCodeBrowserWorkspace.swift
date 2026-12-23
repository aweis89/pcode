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
        space: PCodeSpace? = nil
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

/// The global Browser's presentation in this window: whether its store is on screen,
/// docking and popping it out, and moving pages between it and sessions.
extension PCodeWindowBrowser {
    // MARK: Global browser visibility

    /// True when `globalStore` is currently mounted in the Browser space or popped-out Browser window.
    var isVisible: Bool {
        guard layout.visible.contains(.browser) || presentation.isPoppedOut else { return false }
        if presentation.focusStore == nil { return true }
        return MainActor.assumeIsolated {
            let store = globalStore
            return presentation.focusStore === store || presentation.splitStoreIDs.contains(store.storeID)
        }
    }

    func notifyVisibilityChanged() {
        MainActor.assumeIsolated {
            // Activation publishes the final focus and split together at the end.
            guard registry.started, !host.isRestoringSpace() else { return }
            registry.globalBrowserVisibilityDidChange()
        }
    }

    // MARK: Global browser & session transfer

    /// True when the Browser is mounted full-width inside the main workspace window.
    var isFullWidth: Bool {
        isFocused && !presentation.isPoppedOut
    }

    /// The popped-out Browser window has the keyboard.
    @MainActor
    var isPoppedOutKey: Bool {
        presentation.isPoppedOut && presentation.windowController?.window?.isKeyWindow == true
    }

    /// Detached workspace-level browser store (`projectPath: nil`, no agent attached).
    /// Outlives individual sessions and can be viewed full-width or popped out into its own window.
    @MainActor
    var globalStore: PCodeInspectorBrowserStore {
        registry.globalStore(for: activeSpaceID)
    }

    /// Every store whose tabs the user can share with the browser assistant.
    @MainActor
    var assistantStores: [PCodeInspectorBrowserStore] {
        panes.map(\.browserStore) + registry.globalStores
    }

    /// Opens the browser assistant aimed at `tabIDs` (empty: the tab current at Send), with
    /// an optional page selection and a prefilled prompt. Tabs are captured only at Send.
    @MainActor
    func askAgent(tabIDs: [UUID], selection: String? = nil, prompt: String = "") {
        // The panel lives beside the Browser: bring it (and the tab asked about) forward,
        // also when asked from a session's inspector browser.
        if let first = tabIDs.first, registry.entries.contains(where: { $0.id == first }) {
            showTab(first)
        } else if !isFocused || presentation.isPoppedOut {
            open()
        }
        assistant.ask(tabIDs: tabIDs, selection: selection, prompt: prompt)
    }

    @MainActor
    func toggle() {
        peek.dismiss(restoreFocus: false)
        host.closeDirectoryPicker()
        if presentation.isPoppedOut, let controller = presentation.windowController {
            if controller.window?.isKeyWindow == true {
                controller.window?.performClose(nil)
            } else {
                controller.present()
            }
            return
        }
        if isFocused {
            dismiss()
        } else {
            open()
        }
    }

    /// Opt-in "Follow active session" for the detached Browser. Passive following should
    /// neither raise the window nor create empty tabs.
    @MainActor
    func revealSession(_ id: UUID) {
        guard displayedStore.canAutomaticallySwitchTabs else { return }
        if let entry = registry.mostRecentTab(sessionID: id), entry.canAutomaticallySelect,
           entry.belongs(to: activeSpace), otherOwner(of: entry.store) == nil {
            presentation.focusStore = entry.store
            entry.store.selectTab(entry.id)
            registry.touch(entry.id)
        }
    }

    @MainActor
    func open() {
        // Selecting a sidebar tab changes focus, not the lifetime of an inline sign-in.
        present()
    }

    /// Shows what the Browser has focused without touching the layout or the keyboard: a
    /// popped-out Browser comes forward but doesn't become key. The caller lays out panes.
    @MainActor
    func revealInPlace(preserveExplicitStore: Bool = false) {
        present(activateSpace: false, preserveExplicitStore: preserveExplicitStore)
    }

    @MainActor
    private func endBitwardenProfile() {
        if #available(macOS 15.4, *), PCodeBitwardenBrowser.shared.hasProtectedTabs {
            PCodeBitwardenBrowser.shared.end()
        }
    }

    @MainActor
    func present(activateSpace: Bool = true, preserveExplicitStore: Bool = false) {
        peek.dismiss(restoreFocus: false)
        host.closeDirectoryPicker()
        if presentation.isPoppedOut, let controller = presentation.windowController {
            if activateSpace { controller.present() } else { controller.window?.orderFront(nil) }
            return
        }
        let keepingExplicitStore = preserveExplicitStore && presentation.focusStore != nil
        if #available(macOS 15.4, *), PCodeBitwardenBrowser.shared.inlineStore(for: displayedStore.activeTab) != nil {
            palette = nil
        } else if !keepingExplicitStore, displayedStore.activeTab.isPlaceholder, displayedStore.canAutomaticallySwitchTabs {
            if let last = registry.entries.first(where: {
                $0.canAutomaticallySelect && $0.belongs(to: activeSpace) && otherOwner(of: $0.store) == nil
            }) {
                last.store.selectTab(last.id)
                presentation.focusStore = last.store
            } else if globalStore.canAutomaticallySwitchTabs {
                presentation.focusStore = nil
                let profile = globalStore.profileForNewTab(emptySpaceProfileID)
                if globalStore.activeTab.historyProfileID != profile.id {
                    globalStore.newTab(profileID: profile.id)
                }
            }
        }
        if activateSpace, layout.focused != .browser { host.showBrowserSpace() }
        window?.makeKeyAndOrderFront(nil)
    }

    @MainActor
    func updateSplit(tabIDs: Set<UUID>, owner: UUID) {
        var next = presentation.splitState
        next.update(tabIDs: tabIDs, owner: owner) { [self] id in
            splitTab(id)?.store.storeID
        }
        if next != presentation.splitState {
            presentation.splitState = next
        }
    }

    @MainActor
    func clearSplit(owner: UUID? = nil) {
        if owner == nil { presentation.split = PCodeBrowserSplit() }
        var next = presentation.splitState
        next.clear(owner: owner)
        if next != presentation.splitState {
            presentation.splitState = next
        }
    }

    @MainActor
    func isPoppedOutDisplaying(store: PCodeInspectorBrowserStore) -> Bool {
        presentation.splitState.isPoppedOutDisplaying(
            store: store,
            isPoppedOut: presentation.isPoppedOut,
            displayedStore: displayedStore
        )
    }

    @MainActor
    func isPoppedOutDisplaying(tabID: UUID) -> Bool {
        presentation.splitState.isPoppedOutDisplaying(
            tabID: tabID,
            isPoppedOut: presentation.isPoppedOut,
            displayedStore: displayedStore
        )
    }

    @MainActor
    func dismiss() {
        guard isFocused else { return }
        clearSplit()
        host.hideBrowserSpace()
        guard layout.focused == .sessions else { return }
        host.focusSession()
    }

    @MainActor
    func popOut() {
        peek.dismiss(restoreFocus: false)
        host.closeDirectoryPicker()
        clearSplit()
        let store = displayedStore
        // Unmount from the main window before mounting in the pop-out window so `WKWebView`
        // never fights over two superviews.
        host.hideBrowserSpace()
        presentation.isPoppedOut = true
        if let existing = presentation.windowController {
            existing.present()
            return
        }
        let controller = PCodeGlobalBrowserWindowController(
            browser: self,
            store: store,
            ghostty: ghostty
        ) { [weak self] in
            MainActor.assumeIsolated {
                self?.poppedOutWindowDidClose()
            }
        }
        presentation.windowController = controller
        controller.present()
    }

    @MainActor
    func dock() {
        if let controller = presentation.windowController {
            presentation.windowController = nil
            controller.closeProgrammatically()
        }
        clearSplit()
        if palette?.poppedOut == true { palette = nil }
        presentation.isPoppedOut = false
        host.closeDirectoryPicker()
        host.showBrowserSpace()
        window?.makeKeyAndOrderFront(nil)
    }

    @MainActor
    private func poppedOutWindowDidClose() {
        presentation.windowController = nil
        clearSplit()
        if palette?.poppedOut == true { palette = nil }
        presentation.isPoppedOut = false
    }

    @MainActor
    func teardown() {
        endBitwardenProfile()
        if let controller = presentation.windowController {
            presentation.windowController = nil
            controller.closeProgrammatically()
        }
        clearSplit()
        palette = nil
        presentation.isPoppedOut = false
        host.hideBrowserSpace()
    }
}

/// Choosing a presentation never transfers control. Only Connect changes the RPC store.
@MainActor
extension PCodeWindowBrowser {
    var projectPaths: [String] { host.projectPaths() }

    var defaultProfileID: UUID? {
        get { UserDefaults.standard.string(forKey: "browser.lastProfile").flatMap(UUID.init(uuidString:)) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "browser.lastProfile") }
    }

    var displayedStore: PCodeInspectorBrowserStore {
        presentation.focusStore ?? globalStore
    }

    /// Session stores can be reachable from overlapping Spaces, but the WKWebView
    /// can have only one parent. Route explicit reveals to the existing host.
    func otherOwner(of store: PCodeInspectorBrowserStore) -> PCodeWindowBrowser? {
        host.windows().first { other in
            guard other !== self else { return false }
            if let space = registry.spaceID(for: store) { return other.activeSpaceID == space }
            return other.presentation.focusStore === store
                || other.presentation.splitStoreIDs.contains(store.storeID)
        }
    }

    func showTab(_ id: UUID, beside pane: PCodeSessionPane? = nil) {
        _ = revealTab(id, beside: pane)
    }

    func revealTab(_ id: UUID, beside pane: PCodeSessionPane? = nil) -> PCodeWindowBrowser? {
        guard let entry = registry.entries.first(where: { $0.id == id }),
              entry.store.tabs.contains(where: { $0.id == id }) else { return nil }
        let destination: PCodeWindowBrowser
        if let owner = otherOwner(of: entry.store) {
            owner.host.bringForward()
            destination = owner
        } else if let space = registry.spaceID(for: entry.store), space != activeSpaceID {
            destination = host.switchSpace(space) ?? self
        } else if let project = entry.projectPath, !activeSpace.includesProject(project) {
            destination = host.revealProject(project) ?? self
        } else {
            destination = self
        }
        destination.presentEntry(entry, beside: destination === self ? pane : nil)
        return destination
    }

    private func presentEntry(_ entry: PCodeBrowserEntry, beside pane: PCodeSessionPane?) {
        let id = entry.id
        registry.selectTab(id, in: entry.store)
        if presentation.focusStore !== entry.store { presentation.focusStore = entry.store }
        if pane != nil {
            if presentation.isPoppedOut { dock() }
            revealInPlace(preserveExplicitStore: true)
            host.showBrowserBesideSessions(true, true)
        } else {
            open()
        }
    }

    /// The PiP window's return button: bring the tab on screen (switching away from sessions if
    /// need be) and its window forward, so WebKit has somewhere to put the video back.
    func returnFromPictureInPicture(_ tab: PCodeBrowserTab) {
        guard registry.entries.contains(where: { $0.id == tab.id }) else { return }
        if !Self.isOnScreen(tab.loadedWebView) {
            showTab(tab.id)
        }
        NSApp.activate(ignoringOtherApps: true)
        (tab.loadedWebView?.window ?? window)?.makeKeyAndOrderFront(nil)
    }

    private static func isOnScreen(_ view: NSView?) -> Bool {
        guard let view, let window = view.window else { return false }
        return window.isVisible && !view.isHiddenOrHasHiddenAncestor
    }

    /// The Space's store remembers its own selection even while no window shows it.
    /// Do not open the Browser surface just because the presentation changed.
    func applySpaceSelection() {
        globalStore.configurePlaceholder(profileID: emptySpaceProfileID)
    }

    var emptySpaceProfileID: UUID? { registry.profileID(in: activeSpaceID) ?? defaultProfileID }

    /// A closed pinned tab reopens in place.
    func reopenPinnedTab(_ id: UUID) {
        guard let tab = registry.reopen(id) else { return }
        showRestoredTab(tab)
    }

    func openFavorite(_ id: UUID, newTab: Bool = false) {
        guard let entry = registry.open(favorite: id, newTab: newTab, in: activeSpaceID) else { return }
        // A shared favourite in an unpresented Space can follow the request.
        // Never pull it out of another window or disconnect it from a session.
        if entry.favoriteID != nil, registry.owningSpace(of: entry) == nil,
           let origin = registry.spaceID(for: entry.store), origin != activeSpaceID,
           otherOwner(of: entry.store) == nil {
            registry.move([entry.id], toSpace: activeSpaceID)
        }
        showTab(entry.id)
    }

    func restoreArchivedTab(_ id: UUID) {
        guard let tab = registry.restoreArchived(id) else { return }
        showRestoredTab(tab)
    }

    func showRestoredTab(_ tab: PCodeBrowserTab) {
        showTab(tab.id)
    }

    func popOutTab(_ id: UUID) {
        revealTab(id)?.popOut()
    }

    /// Opens `url` in a newly created tab, or asks its address bar to focus when creating a blank tab.
    static func configureNewTab(_ tab: PCodeBrowserTab, url: URL?) {
        if let url {
            tab.open(url)
        } else {
            tab.requestAddressFocus()
        }
    }

    /// A new tab in the context's profile and folder, loading `url` as a user load.
    func newContextualTab(beside pane: PCodeSessionPane? = nil, url: URL? = nil) {
        if let pane {
            if let owner = otherOwner(of: pane.browserStore) {
                owner.host.bringForward()
                owner.newContextualTab(beside: pane, url: url)
                return
            }
            if presentation.isPoppedOut { dock() }
            let tab = registry.newTab(in: pane.browserStore, inheritingFrom: pane.browserStore)
            Self.configureNewTab(tab, url: url)
            presentation.focusStore = pane.browserStore
            revealInPlace(preserveExplicitStore: true)
            host.showBrowserBesideSessions(true, true)
        } else {
            let tab = registry.newTab(in: globalStore, inheritingFrom: displayedStore)
            Self.configureNewTab(tab, url: url)
            presentation.focusStore = nil
            open()
        }
    }

    func newTab(forProject projectPath: String, url: URL?) {
        let profile = globalStore.settings.defaultProfile(forProject: projectPath).id
        let tab = globalStore.newTab(profileID: profile)
        Self.configureNewTab(tab, url: url)
        presentation.focusStore = nil
        open()
    }

    /// Opens an external web link (e.g. from `pcode open-url`) in Global Browser using
    /// `profileID`. The caller already resolved the destination presentation.
    @discardableResult
    func openExternalWebLink(_ url: URL, profileID: UUID, activate: Bool = true) -> PCodeBrowserTab? {
        let tab = registry.openExternalLink(url, profileID: profileID, in: activeSpaceID, activate: activate)
        if activate, tab != nil {
            presentation.focusStore = nil
            open()
        }
        return tab
    }
    // MARK: ⌘T command palette

    /// Opens the palette in whichever window has the Browser in front: the popped-out
    /// window while it is key, else the main window.
    func showPalette(_ mode: PCodeBrowserPalette.Mode = .all) {
        // The window intercepts ⌘T before the page sees it. The regular palette
        // submits searches to registered tabs, never to an isolated profile.
        var vault: PCodeInspectorBrowserStore?
        if #available(macOS 15.4, *) { vault = PCodeBitwardenBrowser.shared.inlineStore(for: displayedStore.activeTab) }
        palette = Self.routePalette(mode, poppedOut: isPoppedOutKey, vault: vault)
    }

    static func routePalette(_ mode: PCodeBrowserPalette.Mode, poppedOut: Bool,
                                    vault: PCodeInspectorBrowserStore?) -> PCodeBrowserPaletteRequest? {
        if let vault {
            if mode == .all { vault.newTab().requestAddressFocus() }
            return nil
        }
        return PCodeBrowserPaletteRequest(mode: mode, poppedOut: poppedOut)
    }

    /// Closes tabs from the Browser's sidebar. Stays in the active space (never jumping to
    /// another Space's tab) and opens the palette when the Browser has no tabs left.
    func closeTabs(_ ids: [UUID]) {
        let wanted = Set(ids)
        let shown = displayedStore
        let closedShown = shown.tabs.contains { wanted.contains($0.id) }
        for entry in registry.entries where wanted.contains(entry.id) { entry.store.closeTab(entry.id) }
        registry.refresh()
        let browserVisible = layout.visible.contains(.browser) || presentation.isPoppedOut
        if closedShown, browserVisible, Self.isEmpty(displayedStore) { showPalette() }
    }

    /// Only the blank tab a store puts in place of its last one.
    static func isEmpty(_ store: PCodeInspectorBrowserStore) -> Bool {
        store.tabs.count == 1 && store.tabs[0].isPristineBlank
    }

    func reopenTab(_ id: UUID, profileID: UUID) {
        guard let entry = registry.entries.first(where: { $0.id == id }),
              globalStore.settings.profile(id: profileID) != nil else { return }
        // Don't pass a login fragment, credentials or token parameters to another identity.
        let url = URL(string: entry.tab.currentURLString).flatMap(PCodeBrowserHistory.key(for:))
            .flatMap { URL(string: $0) }
        let copy = globalStore.newTab(url: url, profileID: profileID)
        registry.move(copy.id, toFolder: entry.folder)
        presentation.focusStore = nil
        open()
    }

    // MARK: `/browser`: share a tab with a session

    /// Every open tab as the `/browser` picker lists it for `pane`.
    func shareCandidates(for pane: PCodeSessionPane) -> [PCodeBrowserSharePicker.Candidate] {
        registry.shareCandidates(for: pane.browserStore, sessionID: pane.id, projectPath: pane.projectPath,
                                        space: activeSpace)
    }

    /// Bare `/browser`: the open tabs in a picker; choosing one shares it in one step.
    func presentSharePicker(
        for pane: PCodeSessionPane,
        present: (PCodeNativeCommands.Presentation) -> Void,
        toast: @escaping (String) -> Void
    ) {
        let composer = pane.composer
        registry.sync(self)
        let list = composer.state.browserExternal.map(PCodeBrowserSharePicker.externalList)
            ?? PCodeBrowserSharePicker.list(shareCandidates(for: pane), status: composer.browserShareStatus)
        let picker = PCodePicker()
        picker.showLocal(list) { [weak self, weak pane] id, _ in
            guard let self, let pane, let choice = PCodeBrowserSharePicker.choice(for: id) else { return }
            MainActor.assumeIsolated { self.share(choice, with: pane, toast: toast) }
        }
        present(.picker(title: "Browser", picker))
    }

    /// Put the chosen tab in `pane`'s browser, show it there, and turn agent control on.
    /// The toast reports the host's answer, never an optimistic guess.
    func share(_ choice: PCodeBrowserSharePicker.Choice, with pane: PCodeSessionPane, toast: @escaping (String) -> Void) {
        let composer = pane.composer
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
            registry.newTab(in: pane.browserStore, inheritingFrom: pane.browserStore)
            id = pane.browserStore.activeTabID
        case .share(let tabID):
            id = tabID
            if !pane.browserStore.tabs.contains(where: { $0.id == tabID }) {
                // Don't pull a tab out of another pane only to refuse it.
                if let entry = registry.entries.first(where: { $0.id == tabID }) {
                    let profile = entry.store.profile(for: entry.tab)
                    guard profile.allowAgent else {
                        return toast(PCodeBrowserSharePicker.outcomeMessage(
                            "the \(profile.name) profile doesn't allow the agent.",
                            title: entry.tab.displayTitle, enabling: true))
                    }
                }
                connectTab(tabID, to: pane.id)
            }
        }
        guard let tab = pane.browserStore.tabs.first(where: { $0.id == id }) else {
            // `transferTab` refused: an agent or a handoff holds it elsewhere.
            return toast(PCodeBrowserSharePicker.outcomeMessage(
                "another session is using that tab.", title: "the tab", enabling: true))
        }
        pane.browserStore.selectTab(id)
        registry.touch(id)
        if let owner = otherOwner(of: pane.browserStore) {
            owner.host.bringForward()
            owner.presentation.focusStore = pane.browserStore
            owner.revealInPlace(preserveExplicitStore: true)
        } else {
            presentation.focusStore = pane.browserStore
            revealInPlace(preserveExplicitStore: true)
            host.showBrowserBesideSessions(false, false)
        }
        let title = tab.displayTitle
        // Picking the tab is the consent: the agent may use this tab, not just the pane.
        let profile = pane.browserStore.profile(for: tab)
        guard profile.allowAgent else {
            return toast(PCodeBrowserSharePicker.outcomeMessage(
                "the \(profile.name) profile doesn't allow the agent.", title: title, enabling: true))
        }
        // Sharing a tab never allows a page in a profile that asks for each one. If the agent is
        // already asking about this tab, its request is now on screen: point there.
        let asksPerPage = pane.browserStore.settings.requiresPageApproval(tab.historyProfileID)
        if asksPerPage, let request = pane.browserStore.settings.loginBoundary, request.source === tab,
           request.owner == pane.browserStore.storeID, !request.sharing {
            return toast(PCodeBrowserSharePicker.pageRequestMessage)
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
                failure, title: title, enabling: true, alreadyShared: alreadyShared, asksPerPage: asksPerPage))
        }
    }

    func connectTab(_ id: UUID, to paneID: UUID?) {
        guard let entry = registry.entries.first(where: { $0.id == id }) else { return }
        let target = panes.first { $0.id == paneID }
        guard paneID == nil || target != nil else { return }
        let destination = target?.browserStore ?? globalStore
        guard destination !== entry.store else { return }
        if let owner = otherOwner(of: entry.store) ?? otherOwner(of: destination) {
            owner.host.bringForward()
            return
        }
        let full = layout.visible.contains(.browser) || (presentation.isPoppedOut && displayedStore === entry.store)
        guard entry.store.transferTab(id, to: destination, clearPauseState: true) != nil else {
            NSSound.beep()
            return
        }
        registry.sync(self)
        if full {
            presentation.focusStore = destination
        }
    }
}
