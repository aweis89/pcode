import AppKit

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
        case .browser: "Switches to Browser for every link. ⌥-click still previews in the session sidepanel."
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
        // The inspector lists the new tab even when it can't be made active.
        if disposition == .sessionPreview { return .inspector }
        if disposition == .background || !context.canActivate { return .background }
        switch disposition {
        case .sessionPreview, .background:
            return .background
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
            browserVisible: spaceLayout.visible.contains(.browser) || isGlobalBrowserPoppedOut,
            browserPoppedOut: isGlobalBrowserPoppedOut,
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
        switch presentation {
        case .background:
            break
        case .inspector:
            openBrowser(for: pane)
        case .visibleBrowser:
            let before = spaceLayout
            showBrowserTab(tab.id)
            if before.focused == .sessions, !isGlobalBrowserPoppedOut {
                // Reveal, don't take over: the person is likely mid-conversation.
                spaceLayout = before
                selectedPane?.focusInput()
            }
            if linkLayoutReturn?.holds(for: spaceLayout) == true { linkLayoutReturn?.tabIDs.insert(tab.id) }
            closeInspectorBrowser(of: pane)
        case .besideSessions:
            let before = spaceLayout
            var next = before
            next.place(.browser, beside: .sessions)
            showBrowserTab(tab.id)
            spaceLayout = next
            selectedPane?.focusInput()
            closeInspectorBrowser(of: pane)
            rememberLinkLayout(restore: before, tabID: tab.id)
        case .fullWidth:
            let before = spaceLayout
            showBrowserTab(tab.id)
            spaceLayout.keep(.browser)
            closeInspectorBrowser(of: pane)
            rememberLinkLayout(restore: before, tabID: tab.id)
        }
        return true
    }

    /// Moves a tab showing in a session's inspector into a Browser pane beside Sessions,
    /// without reloading it.
    func promoteInspectorTab(_ id: UUID, from pane: PCodeSessionPane) {
        var next = spaceLayout
        if !next.visible.contains(.browser) { next.place(.browser, beside: .sessions) }
        // The inspector lets go of the web view so the Browser can mount it.
        pane.inspectorState.isOpen = false
        showBrowserTab(id)
        if !isGlobalBrowserPoppedOut { spaceLayout = next }
    }

    /// A session's inspector can't show the tab the Browser pane now has, so don't leave it
    /// on a "Show Here" placeholder.
    private func closeInspectorBrowser(of pane: PCodeSessionPane) {
        let inspector = pane.inspectorState
        guard inspector.isOpen, inspector.activeTab == .browser, displayedBrowserStore === pane.browserStore else { return }
        inspector.isOpen = false
    }

    private func rememberLinkLayout(restore: PCodeSpaceLayout, tabID: UUID) {
        guard !restore.sameArrangement(as: spaceLayout) else { return }
        if var existing = linkLayoutReturn, existing.holds(for: spaceLayout) {
            existing.tabIDs.insert(tabID)
            linkLayoutReturn = existing
        } else {
            linkLayoutReturn = PCodeLinkLayoutReturn(restore: restore, applied: spaceLayout, tabIDs: [tabID])
        }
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
