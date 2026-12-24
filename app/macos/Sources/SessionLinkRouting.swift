import AppKit
import SwiftUI

/// Shared by SwiftUI links and AppKit transcripts. Bind the source, not the selected
/// pane: a Peek can belong to another session, or have no live session at all.
struct WebLinks {
    weak var workspace: Workspace?
    var projectPath: String?
    var enabled: @MainActor () -> Bool = { BrowserSettingsStore.shared.opensWebLinksInPcode }
    var session: (@MainActor (URL, LinkDisposition?) -> Bool)?

    static func session(_ pane: SessionPane) -> Self {
        session { [weak pane] in pane }
    }

    static func session(_ resolve: @escaping @MainActor () -> SessionPane?) -> Self {
        Self(session: { url, disposition in
            resolve()?.openWebLink(url, checkSetting: false, disposition: disposition) ?? false
        })
    }

    /// False leaves the URL to the system. Read settings at click time, even for parked views.
    @MainActor
    func openInPcode(_ url: URL, disposition: LinkDisposition? = nil) -> Bool {
        guard BrowserLinkTarget.isWebLink(url), enabled() else { return false }
        if let session { return session(url, disposition) }
        guard let destination = workspace ?? WorkspaceController.navigationWorkspace() else { return false }
        // Saved sessions have no tab store. Use the project's identity without waking
        // the session or handing the link to the agent in the selected pane.
        let profile = BrowserSettingsStore.shared.profileForLink(
            projectPath: projectPath, spaceProfileID: destination.activeSpace.profileID)
        return destination.browser.openExternalWebLink(url, profileID: profile.id, activate: disposition != .background) != nil
    }

    @MainActor
    func open(_ url: URL, disposition: LinkDisposition? = nil) {
        if !openInPcode(url, disposition: disposition) { NSWorkspace.shared.open(url) }
    }

    var action: OpenURLAction {
        OpenURLAction { url in
            MainActor.assumeIsolated {
                let disposition = LinkDisposition.forClick(NSEvent.modifierFlags)
                return openInPcode(url, disposition: disposition) ? .handled : .systemAction
            }
        }
    }
}

private enum WebLinksKey: EnvironmentKey {
    static let defaultValue = WebLinks()
}

extension EnvironmentValues {
    var pcodeWebLinks: WebLinks {
        get { self[WebLinksKey.self] }
        set { self[WebLinksKey.self] = newValue }
    }
}

extension View {
    func pcodeWebLinks(_ links: WebLinks) -> some View {
        environment(\.pcodeWebLinks, links).environment(\.openURL, links.action)
    }
}

/// Settings > Browser > Session links: where a web link clicked in a session shows up when
/// Open Links In is Pcode Browser. The tab always belongs to the session (its profile,
/// space and agent access); this only picks where it's displayed.
enum SessionLinkMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The Browser pane if one is showing, else beside Sessions or full width by window size.
    case automatic
    /// Browser beside Sessions whenever both fit.
    case beside
    /// Browser on its own, full width.
    case browser

    var id: String { rawValue }

    var label: String {
        switch self {
        case .automatic: "Automatic"
        case .beside: "Beside Sessions"
        case .browser: "Browser (Full Width)"
        }
    }

    var detail: String {
        switch self {
        case .automatic:
            "Opens in the Browser pane if one is showing, else beside Sessions in a wide window "
                + "and full width in a laptop-sized one. "
                + "⌘-click opens in the background, ⇧-click full width, ⌥-click beside Sessions."
        case .beside:
            "Opens in the Browser pane if one is showing, else puts Browser beside Sessions, "
                + "unless the window is too narrow for both. ⇧-click opens full width."
        case .browser:
            "Switches to Browser for every link, or uses the Browser that's already showing. "
                + "⌥-click opens Browser beside Sessions."
        }
    }

    var disposition: LinkDisposition {
        switch self {
        case .automatic: .automatic
        case .beside: .besideSessions
        case .browser: .fullWidth
        }
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "browser": self = .browser
        case "beside": self = .beside
        // Includes the legacy "sidepanel" setting.
        default: self = .automatic
        }
    }
}

/// How the person asked for a session link to open. Modifier keys and the link menu pick one;
/// otherwise the Session links setting does.
enum LinkDisposition: Equatable, Sendable {
    case automatic
    /// A new tab, with no change to layout or focus.
    case background
    case fullWidth
    /// Browser placed beside Sessions.
    case besideSessions

    /// The disposition for a click with `modifiers`, or nil to use the setting. A terminal
    /// needs ⌘ to click a link at all, so ⌘ means nothing extra there.
    static func forClick(_ modifiers: NSEvent.ModifierFlags, inTerminal: Bool = false) -> Self? {
        let flags = modifiers.intersection([.command, .shift, .option])
        if flags.contains(.option) { return .besideSessions }
        if flags.contains(.shift) { return .fullWidth }
        if flags.contains(.command), !inTerminal { return .background }
        return nil
    }
}

/// Where a link ends up on screen.
enum LinkPresentation: Equatable {
    case background
    /// The Browser that's already visible (a workspace pane or its own window). No layout change.
    case visibleBrowser
    /// Browser beside Sessions, keeping the session focused.
    case besideSessions
    case fullWidth
}

/// What `LinkPresentation.resolve` needs to know about the window.
struct LinkLayoutContext: Equatable {
    /// A Browser pane in the window, or the Browser in its own window.
    var browserVisible: Bool
    var browserPoppedOut = false
    var sessionsVisible: Bool
    var windowWidth: CGFloat
    /// False while the agent is driving the session's browser or a fill or handoff waits:
    /// untargeted agent actions land on the active tab, so the link mustn't become it.
    var canActivate: Bool

    /// Below this window width, two panes would leave neither usable.
    static let splitMinimumWidth: CGFloat = 1000
    /// From this window width, a page beside Sessions still gets a desktop-sized pane, so
    /// Automatic splits. Above any MacBook's default resolution (1728 pt on the 16-inch),
    /// below a maximized window on a 1920 pt display.
    static let automaticSplitMinimumWidth: CGFloat = 1800

    var canSplit: Bool { sessionsVisible && windowWidth >= Self.splitMinimumWidth }
    var splitsAutomatically: Bool { sessionsVisible && windowWidth >= Self.automaticSplitMinimumWidth }
}

extension LinkPresentation {
    /// Respect a layout the person already made; create a sensible one when they haven't.
    /// `explicit` is a modifier click or menu choice; otherwise the disposition came from the
    /// setting, and a Browser that's already showing wins over changing the layout.
    static func resolve(
        _ disposition: LinkDisposition, in context: LinkLayoutContext, explicit: Bool = true
    ) -> Self {
        // While the agent is driving or waiting on this session's store, keep the new tab
        // in the background so it never hijacks the agent's active tab.
        if disposition == .background || !context.canActivate { return .background }
        switch disposition {
        case .background:
            return .background
        case .besideSessions:
            if context.browserPoppedOut || (!explicit && context.browserVisible) { return .visibleBrowser }
            return context.canSplit ? .besideSessions : .fullWidth
        case .fullWidth:
            // Don't drag a Browser the person put in its own window back into this one.
            if context.browserPoppedOut || (!explicit && context.browserVisible) { return .visibleBrowser }
            return .fullWidth
        case .automatic:
            if context.browserVisible { return .visibleBrowser }
            return context.splitsAutomatically ? .besideSessions : .fullWidth
        }
    }
}

/// A layout that opening a link created, and what to go back to once its links are closed.
/// Only kept while nobody has rearranged or resized the panes since: after that the layout is
/// the person's own.
struct LinkLayoutReturn: Equatable {
    var restore: SpaceLayout
    var applied: SpaceLayout
    var tabIDs: Set<UUID>

    /// What to remember after a link opened tab `id` and moved the layout from `before` to
    /// `now`. A return that still held for `before` carries on (keeping its original layout
    /// to go back to, with the new tab added); a layout the link didn't change is the
    /// person's own and isn't tracked.
    static func after(_ pending: Self?, before: SpaceLayout, now: SpaceLayout, adding id: UUID) -> Self? {
        let base = pending?.holds(for: before) == true ? pending : nil
        let restore = base?.restore ?? before
        guard !restore.sameArrangement(as: now) else { return nil }
        return Self(restore: restore, applied: now, tabIDs: (base?.tabIDs ?? []).union([id]))
    }

    /// Whether `layout` is still the one the link made. Maximizing a pane doesn't change it.
    func holds(for layout: SpaceLayout) -> Bool { applied.sameSurfaces(as: layout) }

    /// The layout to go back to once none of `tabIDs` is open, or nil to keep this one.
    func restoring(liveTabIDs: Set<UUID>) -> SpaceLayout? {
        tabIDs.isDisjoint(with: liveTabIDs) ? restore : nil
    }
}

@MainActor
extension Workspace {
    func linkLayoutContext(for pane: SessionPane) -> LinkLayoutContext {
        LinkLayoutContext(
            browserVisible: spaceLayout.visible.contains(.browser) || browser.presentation.isPoppedOut,
            browserPoppedOut: browser.presentation.isPoppedOut,
            sessionsVisible: spaceLayout.visible.contains(.sessions),
            windowWidth: window?.frame.width ?? .infinity,
            canActivate: pane.browserStore.canActivateUserLink)
    }

    /// Opens a web link clicked in `pane` as a tab of that session, then shows it where
    /// `disposition` (or, for nil, the Session links setting) and the current layout say.
    @discardableResult
    func openSessionLink(_ url: URL, from pane: SessionPane, disposition: LinkDisposition? = nil) -> Bool {
        guard BrowserLinkTarget.isWebLink(url), panes.contains(where: { $0 === pane }) else { return false }
        let presentation = LinkPresentation.resolve(
            disposition ?? BrowserSettingsStore.shared.sessionLinks.disposition,
            in: linkLayoutContext(for: pane), explicit: disposition != nil)
        let tab = pane.browserStore.openUserLink(url, activate: presentation != .background)
        let before = spaceLayout
        // Changing the layout below drops a pending return, so hold on to it for merging.
        let pending = linkLayoutReturn
        var next = before
        switch presentation {
        case .background:
            return true
        case .visibleBrowser:
            break
        case .besideSessions:
            next.place(.browser, beside: .sessions)
        case .fullWidth:
            next.keep(.browser)
        }
        guard showInBrowser(tab.id, of: pane.browserStore) else {
            return true
        }
        spaceLayout = next
        // Reveal, don't take over: the person is likely mid-conversation.
        if next.focused == .sessions { selectedPane?.focusInput() }
        linkLayoutReturn = LinkLayoutReturn.after(pending, before: before, now: spaceLayout, adding: tab.id)
        return true
    }

    /// Points the Browser at `id` and brings it on screen, leaving the layout and the keyboard
    /// to the caller. Unlike `browser.showTab`, works for a tab the registry hasn't listed yet.
    /// Returns false when another window already owns `store` (and was focused instead), so the
    /// caller never mounts a second copy of the same WKWebView or mutates this window's layout.
    @discardableResult
    func showInBrowser(_ id: UUID, of store: InspectorBrowserStore) -> Bool {
        store.selectTab(id)
        browserRegistry.touch(id)
        if let owner = browser.otherOwner(of: store) {
            owner.host.bringForward()
            if owner.presentation.focusStore !== store { owner.presentation.focusStore = store }
            owner.revealInPlace(preserveExplicitStore: true)
            return false
        }
        browser.presentation.focusStore = store === browser.globalStore ? nil : store
        browser.revealInPlace(preserveExplicitStore: true)
        return true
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
