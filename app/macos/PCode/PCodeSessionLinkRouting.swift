import AppKit
import SwiftUI

/// Shared by SwiftUI links and AppKit transcripts. Bind the source, not the selected
/// pane: a Peek can belong to another session, or have no live session at all.
struct PCodeWebLinks {
    weak var workspace: PCodeWorkspace?
    var projectPath: String?
    var enabled: @MainActor () -> Bool = { PCodeBrowserSettingsStore.shared.opensWebLinksInPcode }
    var session: (@MainActor (URL, PCodeLinkDisposition?) -> Bool)?

    static func session(_ pane: PCodeSessionPane) -> Self {
        session { [weak pane] in pane }
    }

    static func session(_ resolve: @escaping @MainActor () -> PCodeSessionPane?) -> Self {
        Self(session: { url, disposition in
            resolve()?.openWebLink(url, checkSetting: false, disposition: disposition) ?? false
        })
    }

    /// False leaves the URL to the system. Read settings at click time, even for parked views.
    @MainActor
    func openInPcode(_ url: URL, disposition: PCodeLinkDisposition? = nil) -> Bool {
        guard PCodeBrowserLinkTarget.isWebLink(url), enabled() else { return false }
        if let session { return session(url, disposition) }
        guard let destination = workspace ?? PCodeWorkspaceController.navigationWorkspace() else { return false }
        // Saved sessions have no tab store. Use the project's identity without waking
        // the session or handing the link to the agent in the selected pane.
        let profile = PCodeBrowserSettingsStore.shared.profileForLink(
            projectPath: projectPath, spaceProfileID: destination.activeSpace.profileID)
        return destination.browser.openExternalWebLink(url, profileID: profile.id, activate: disposition != .background) != nil
    }

    @MainActor
    func open(_ url: URL, disposition: PCodeLinkDisposition? = nil) {
        if !openInPcode(url, disposition: disposition) { NSWorkspace.shared.open(url) }
    }

    var action: OpenURLAction {
        OpenURLAction { url in
            MainActor.assumeIsolated {
                let disposition = PCodeLinkDisposition.forClick(NSEvent.modifierFlags)
                return openInPcode(url, disposition: disposition) ? .handled : .systemAction
            }
        }
    }
}

private enum PCodeWebLinksKey: EnvironmentKey {
    static let defaultValue = PCodeWebLinks()
}

extension EnvironmentValues {
    var pcodeWebLinks: PCodeWebLinks {
        get { self[PCodeWebLinksKey.self] }
        set { self[PCodeWebLinksKey.self] = newValue }
    }
}

extension View {
    func pcodeWebLinks(_ links: PCodeWebLinks) -> some View {
        environment(\.pcodeWebLinks, links).environment(\.openURL, links.action)
    }
}

/// Settings > Browser > Session links: where a web link clicked in a session shows up when
/// Open Links In is Pcode Browser. The tab always belongs to the session (its profile,
/// space and agent access); this only picks where it's displayed.
enum PCodeSessionLinkMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The Browser pane if one is showing, else Browser beside Sessions.
    case automatic
    /// Browser on its own, full width.
    case browser
    /// The session's own browser inspector.
    case sidepanel

    var id: String { rawValue }

    var label: String {
        switch self {
        case .automatic: "Automatic"
        case .browser: "Browser (Full Width)"
        case .sidepanel: "Session Sidepanel"
        }
    }

    var detail: String {
        switch self {
        case .automatic:
            "Opens in the Browser pane if one is showing, else puts Browser beside Sessions. "
                + "⌘-click opens in the background, ⇧-click full width, ⌥-click in the session sidepanel."
        case .browser:
            "Switches to Browser for every link, or uses the Browser that's already showing. "
                + "⌥-click still previews in the session sidepanel."
        case .sidepanel: "Opens in the session's own browser panel. ⇧-click still opens Browser full width."
        }
    }

    var disposition: PCodeLinkDisposition {
        switch self {
        case .automatic: .automatic
        case .browser: .fullWidth
        case .sidepanel: .sessionPreview
        }
    }
}

/// How the person asked for a session link to open. Modifier keys and the link menu pick one;
/// otherwise the Session links setting does.
enum PCodeLinkDisposition: Equatable, Sendable {
    case automatic
    /// A new tab, with no change to layout or focus.
    case background
    case fullWidth
    case sessionPreview

    /// The disposition for a click with `modifiers`, or nil to use the setting. A terminal
    /// needs ⌘ to click a link at all, so ⌘ means nothing extra there.
    static func forClick(_ modifiers: NSEvent.ModifierFlags, inTerminal: Bool = false) -> Self? {
        let flags = modifiers.intersection([.command, .shift, .option])
        if flags.contains(.option) { return .sessionPreview }
        if flags.contains(.shift) { return .fullWidth }
        if flags.contains(.command), !inTerminal { return .background }
        return nil
    }
}

/// Where a link ends up on screen.
enum PCodeLinkPresentation: Equatable {
    case background
    case inspector
    /// The Browser that's already visible (a workspace pane or its own window). No layout change.
    case visibleBrowser
    /// Browser beside Sessions, keeping the session focused.
    case besideSessions
    case fullWidth
}

/// What `PCodeLinkPresentation.resolve` needs to know about the window.
struct PCodeLinkLayoutContext: Equatable {
    /// A Browser pane in the window, or the Browser in its own window.
    var browserVisible: Bool
    var browserPoppedOut = false
    var sessionsVisible: Bool
    var inspectorShowsBrowser: Bool
    /// Too narrow for two usable panes.
    var narrow: Bool
    /// False while the agent is driving the session's browser or a fill or handoff waits:
    /// untargeted agent actions land on the active tab, so the link mustn't become it.
    var canActivate: Bool
}

extension PCodeLinkPresentation {
    /// Respect a layout the person already made; create a sensible one when they haven't.
    /// `explicit` is a modifier click or menu choice; otherwise the disposition came from the
    /// setting, and a Browser that's already showing wins over going full width.
    static func resolve(
        _ disposition: PCodeLinkDisposition, in context: PCodeLinkLayoutContext, explicit: Bool = true
    ) -> Self {
        if disposition == .background { return .background }
        // A tab that can't be made active still shows up in the inspector's tab list, as
        // feedback that the click did something.
        if disposition == .sessionPreview || !context.canActivate { return .inspector }
        switch disposition {
        case .sessionPreview, .background:
            return .inspector
        case .fullWidth:
            // Don't drag a Browser the person put in its own window back into this one.
            if context.browserPoppedOut || (!explicit && context.browserVisible) { return .visibleBrowser }
            return .fullWidth
        case .automatic:
            if context.browserVisible { return .visibleBrowser }
            if context.inspectorShowsBrowser { return .inspector }
            if !context.sessionsVisible || context.narrow { return .fullWidth }
            return .besideSessions
        }
    }
}

/// A layout that opening a link created, and what to go back to once its links are closed.
/// Only kept while nobody has rearranged or resized the panes since: after that the layout is
/// the person's own.
struct PCodeLinkLayoutReturn: Equatable {
    var restore: PCodeSpaceLayout
    var applied: PCodeSpaceLayout
    var tabIDs: Set<UUID>

    /// What to remember after a link opened tab `id` and moved the layout from `before` to
    /// `now`. A return that still held for `before` carries on (keeping its original layout
    /// to go back to, with the new tab added); a layout the link didn't change is the
    /// person's own and isn't tracked.
    static func after(_ pending: Self?, before: PCodeSpaceLayout, now: PCodeSpaceLayout, adding id: UUID) -> Self? {
        let base = pending?.holds(for: before) == true ? pending : nil
        let restore = base?.restore ?? before
        guard !restore.sameArrangement(as: now) else { return nil }
        return Self(restore: restore, applied: now, tabIDs: (base?.tabIDs ?? []).union([id]))
    }

    /// Whether `layout` is still the one the link made.
    func holds(for layout: PCodeSpaceLayout) -> Bool { applied.sameArrangement(as: layout) }

    /// The layout to go back to once none of `tabIDs` is open, or nil to keep this one.
    func restoring(liveTabIDs: Set<UUID>) -> PCodeSpaceLayout? {
        tabIDs.isDisjoint(with: liveTabIDs) ? restore : nil
    }
}

@MainActor
extension PCodeWorkspace {
    /// Below this window width, two panes would leave neither usable.
    static let linkSplitMinimumWidth: CGFloat = 1000

    func linkLayoutContext(for pane: PCodeSessionPane) -> PCodeLinkLayoutContext {
        let inspector = pane.inspectorState
        return PCodeLinkLayoutContext(
            browserVisible: spaceLayout.visible.contains(.browser) || browser.presentation.isPoppedOut,
            browserPoppedOut: browser.presentation.isPoppedOut,
            sessionsVisible: spaceLayout.visible.contains(.sessions),
            inspectorShowsBrowser: selectedPane === pane && inspector.isOpen && inspector.activeTab == .browser,
            narrow: (window?.frame.width ?? .infinity) < Self.linkSplitMinimumWidth,
            canActivate: pane.browserStore.canActivateUserLink)
    }

    /// Opens a web link clicked in `pane` as a tab of that session, then shows it where
    /// `disposition` (or, for nil, the Session links setting) and the current layout say.
    @discardableResult
    func openSessionLink(_ url: URL, from pane: PCodeSessionPane, disposition: PCodeLinkDisposition? = nil) -> Bool {
        guard PCodeBrowserLinkTarget.isWebLink(url), panes.contains(where: { $0 === pane }) else { return false }
        let presentation = PCodeLinkPresentation.resolve(
            disposition ?? PCodeBrowserSettingsStore.shared.sessionLinks.disposition,
            in: linkLayoutContext(for: pane), explicit: disposition != nil)
        let tab = pane.browserStore.openUserLink(url, activate: presentation != .background)
        let before = spaceLayout
        // Changing the layout below drops a pending return, so hold on to it for merging.
        let pending = linkLayoutReturn
        var next = before
        switch presentation {
        case .background:
            return true
        case .inspector:
            // The Browser can't keep this session's web view while the inspector shows it.
            if browser.displayedStore === pane.browserStore { browser.presentation.focusStore = nil }
            openBrowser(for: pane)
            return true
        case .visibleBrowser:
            break
        case .besideSessions:
            next.place(.browser, beside: .sessions)
        case .fullWidth:
            next.keep(.browser)
        }
        // The inspector lets go of the web view so the Browser can mount it.
        closeInspectorBrowser(of: pane)
        showInBrowser(tab.id, of: pane.browserStore)
        spaceLayout = next
        // Reveal, don't take over: the person is likely mid-conversation.
        if next.focused == .sessions { selectedPane?.focusInput() }
        linkLayoutReturn = PCodeLinkLayoutReturn.after(pending, before: before, now: spaceLayout, adding: tab.id)
        return true
    }

    /// Moves a tab showing in a session's inspector into a Browser pane beside Sessions,
    /// without reloading it.
    func promoteInspectorTab(_ id: UUID, from pane: PCodeSessionPane) {
        guard let entry = browserRegistry.entries.first(where: { $0.id == id }) else { return }
        var next = spaceLayout
        if !browser.presentation.isPoppedOut, !next.visible.contains(.browser) { next.place(.browser, beside: .sessions) }
        pane.inspectorState.isOpen = false
        showInBrowser(id, of: entry.store)
        spaceLayout = next
    }

    /// Points the Browser at `id` and brings it on screen, leaving the layout and the keyboard
    /// to the caller. Unlike `browser.showTab`, works for a tab the registry hasn't listed yet.
    private func showInBrowser(_ id: UUID, of store: PCodeInspectorBrowserStore) {
        store.selectTab(id)
        browser.presentation.focusStore = store === browser.globalStore ? nil : store
        browserRegistry.touch(id)
        browser.revealInPlace()
    }

    /// A session's inspector can't show the tab the Browser is about to, so don't leave it
    /// on a "Show Here" placeholder.
    private func closeInspectorBrowser(of pane: PCodeSessionPane) {
        let inspector = pane.inspectorState
        guard inspector.isOpen, inspector.activeTab == .browser else { return }
        inspector.isOpen = false
    }

    /// Called when Browser tabs come and go: once every tab a link-made layout opened is
    /// closed, go back to the layout from before.
    func restoreLinkLayoutIfDone(liveTabIDs: Set<UUID>) {
        guard let pending = linkLayoutReturn else { return }
        guard pending.holds(for: spaceLayout) else {
            linkLayoutReturn = nil
            return
        }
        guard let restore = pending.restoring(liveTabIDs: liveTabIDs) else { return }
        linkLayoutReturn = nil
        spaceLayout = restore
        if spaceLayout.focused == .sessions { selectedPane?.focusInput() }
    }
}
