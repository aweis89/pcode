import AppKit
import Foundation
import Testing
@testable import Ghostty

struct PCodeSessionLinkRoutingTests {
    private func context(
        browser: Bool = false, poppedOut: Bool = false, sessions: Bool = true,
        inspector: Bool = false, narrow: Bool = false, canActivate: Bool = true
    ) -> PCodeLinkLayoutContext {
        PCodeLinkLayoutContext(
            browserVisible: browser || poppedOut, browserPoppedOut: poppedOut, sessionsVisible: sessions,
            inspectorShowsBrowser: inspector, narrow: narrow, canActivate: canActivate)
    }

    @Test func automaticRespectsTheLayoutAlreadyThere() {
        #expect(PCodeLinkPresentation.resolve(.automatic, in: context()) == .besideSessions)
        #expect(PCodeLinkPresentation.resolve(.automatic, in: context(browser: true)) == .visibleBrowser)
        #expect(PCodeLinkPresentation.resolve(.automatic, in: context(poppedOut: true)) == .visibleBrowser)
        // A visible Browser pane wins over the session's own inspector.
        #expect(PCodeLinkPresentation.resolve(.automatic, in: context(browser: true, inspector: true)) == .visibleBrowser)
        #expect(PCodeLinkPresentation.resolve(.automatic, in: context(inspector: true)) == .inspector)
        #expect(PCodeLinkPresentation.resolve(.automatic, in: context(narrow: true)) == .fullWidth)
        #expect(PCodeLinkPresentation.resolve(.automatic, in: context(sessions: false)) == .fullWidth)
    }

    @Test func explicitChoicesAndBusyBrowsers() {
        #expect(PCodeLinkPresentation.resolve(.background, in: context(browser: true)) == .background)
        #expect(PCodeLinkPresentation.resolve(.sessionPreview, in: context(browser: true)) == .inspector)
        #expect(PCodeLinkPresentation.resolve(.fullWidth, in: context(browser: true)) == .fullWidth)
        #expect(PCodeLinkPresentation.resolve(.fullWidth, in: context(poppedOut: true)) == .visibleBrowser)
        // From the setting, a Browser already on screen is used as is.
        #expect(PCodeLinkPresentation.resolve(.fullWidth, in: context(browser: true), explicit: false) == .visibleBrowser)
        #expect(PCodeLinkPresentation.resolve(.fullWidth, in: context(), explicit: false) == .fullWidth)
        // The agent is driving: the link can't become the active tab, so it's listed in the
        // session's sidepanel instead of vanishing.
        #expect(PCodeLinkPresentation.resolve(.automatic, in: context(browser: true, canActivate: false)) == .inspector)
        #expect(PCodeLinkPresentation.resolve(.fullWidth, in: context(canActivate: false)) == .inspector)
        #expect(PCodeLinkPresentation.resolve(.sessionPreview, in: context(canActivate: false)) == .inspector)
        #expect(PCodeLinkPresentation.resolve(.background, in: context(canActivate: false)) == .background)
    }

    @Test func clickModifiers() {
        #expect(PCodeLinkDisposition.forClick([]) == nil)
        #expect(PCodeLinkDisposition.forClick(.command) == .background)
        #expect(PCodeLinkDisposition.forClick(.shift) == .fullWidth)
        #expect(PCodeLinkDisposition.forClick(.option) == .sessionPreview)
        #expect(PCodeLinkDisposition.forClick([.command, .shift]) == .fullWidth)
        #expect(PCodeLinkDisposition.forClick(.capsLock) == nil)
        // The terminal needs ⌘ just to click a link.
        #expect(PCodeLinkDisposition.forClick(.command, inTerminal: true) == nil)
        #expect(PCodeLinkDisposition.forClick([.command, .option], inTerminal: true) == .sessionPreview)
    }

    @Test func placingBrowserBesideSessionsKeepsSessionsAndFocus() {
        var single = PCodeSpaceLayout()
        single.place(.browser, beside: .sessions)
        #expect(single.visible == [.sessions, .browser] && single.focused == .sessions)

        var withBoard = PCodeSpaceLayout()
        withBoard.split(with: .board)
        withBoard.activate(.sessions)
        withBoard.place(.browser, beside: .sessions)
        #expect(withBoard.visible == [.sessions, .browser] && withBoard.focused == .sessions)

        var sessionsOnRight = PCodeSpaceLayout()
        sessionsOnRight.split(with: .board, onLeft: true)
        sessionsOnRight.place(.browser, beside: .sessions)
        #expect(sessionsOnRight.visible == [.browser, .sessions] && sessionsOnRight.focused == .sessions)

        var maximized = PCodeSpaceLayout()
        maximized.split(with: .board)
        maximized.activate(.sessions)
        maximized.maximize()
        maximized.place(.browser, beside: .sessions)
        #expect(maximized.visible == [.sessions, .browser])
    }

    @Test func linkMadeLayoutReturnsOnlyWhileUntouched() {
        let before = PCodeSpaceLayout()
        var applied = before
        applied.place(.browser, beside: .sessions)
        let first = UUID(), second = UUID()
        let pending = PCodeLinkLayoutReturn(restore: before, applied: applied, tabIDs: [first, second])

        var focusedBrowser = applied
        focusedBrowser.activate(.browser)
        #expect(pending.holds(for: focusedBrowser))
        var swapped = applied
        swapped.swapSides()
        #expect(!pending.holds(for: swapped))

        #expect(pending.restoring(liveTabIDs: [second, UUID()]) == nil)
        #expect(pending.restoring(liveTabIDs: [UUID()]) == before)
    }

    @Test func chainedLinksKeepTheOriginalLayoutToReturnTo() throws {
        let original = PCodeSpaceLayout()
        var beside = original
        beside.place(.browser, beside: .sessions)
        let first = UUID(), second = UUID(), third = UUID()

        // A link into a Browser that was already showing isn't tracked.
        #expect(PCodeLinkLayoutReturn.after(nil, before: beside, now: beside, adding: first) == nil)

        let split = try #require(PCodeLinkLayoutReturn.after(nil, before: original, now: beside, adding: first))
        #expect(split.restore == original && split.tabIDs == [first])

        // Another link into the same split joins it.
        let joined = try #require(PCodeLinkLayoutReturn.after(split, before: beside, now: beside, adding: second))
        #expect(joined.tabIDs == [first, second])

        // Going full width from there still returns to the original single pane.
        var full = beside
        full.keep(.browser)
        let widened = try #require(PCodeLinkLayoutReturn.after(joined, before: beside, now: full, adding: third))
        #expect(widened.restore == original && widened.tabIDs == [first, second, third])

        // Once the person rearranged things, a stale return doesn't carry over.
        var swapped = beside
        swapped.swapSides()
        let fresh = try #require(PCodeLinkLayoutReturn.after(split, before: swapped, now: full, adding: third))
        #expect(fresh.restore == swapped && fresh.tabIDs == [third])
    }

    @Test func sessionLinksSettingRoundTripsAndDefaults() throws {
        var settings = PCodeBrowserSettings()
        #expect(settings.sessionLinks == .automatic)
        settings.sessionLinks = .sidepanel
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(PCodeBrowserSettings.self, from: data).sessionLinks == .sidepanel)
        let legacy = Data(#"{"openLinksIn":"pcode","sessionLinks":"bogus"}"#.utf8)
        #expect(try JSONDecoder().decode(PCodeBrowserSettings.self, from: legacy).sessionLinks == .automatic)
        #expect(PCodeSessionLinkMode.automatic.disposition == .automatic)
        #expect(PCodeSessionLinkMode.browser.disposition == .fullWidth)
        #expect(PCodeSessionLinkMode.sidepanel.disposition == .sessionPreview)
    }
}
