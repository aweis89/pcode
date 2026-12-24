import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

struct SessionLinkRoutingTests {
    private func context(
        browser: Bool = false, poppedOut: Bool = false, sessions: Bool = true,
        width: CGFloat = 1920, canActivate: Bool = true
    ) -> LinkLayoutContext {
        LinkLayoutContext(
            browserVisible: browser || poppedOut, browserPoppedOut: poppedOut, sessionsVisible: sessions,
            windowWidth: width, canActivate: canActivate)
    }

    @Test func automaticRespectsTheLayoutAlreadyThere() {
        #expect(LinkPresentation.resolve(.automatic, in: context()) == .besideSessions)
        #expect(LinkPresentation.resolve(.automatic, in: context(browser: true)) == .visibleBrowser)
        #expect(LinkPresentation.resolve(.automatic, in: context(poppedOut: true)) == .visibleBrowser)
        #expect(LinkPresentation.resolve(.automatic, in: context(sessions: false)) == .fullWidth)
    }

    @Test func automaticSplitsOnlyInWideWindows() {
        // Full-screen windows on a 14-inch and a 16-inch MacBook.
        for width: CGFloat in [900, 1512, 1728] {
            #expect(LinkPresentation.resolve(.automatic, in: context(width: width)) == .fullWidth)
            #expect(LinkPresentation.resolve(.automatic, in: context(browser: true, width: width)) == .visibleBrowser)
        }
        for width: CGFloat in [1800, 2560] {
            #expect(LinkPresentation.resolve(.automatic, in: context(width: width)) == .besideSessions)
        }
        // Asking for the split, by ⌥-click or the setting, still gets it on a laptop.
        for explicit in [true, false] {
            #expect(LinkPresentation.resolve(
                .besideSessions, in: context(width: 1512), explicit: explicit) == .besideSessions)
        }
    }

    @Test func explicitChoicesAndBusyBrowsers() {
        #expect(LinkPresentation.resolve(.background, in: context(browser: true)) == .background)
        #expect(LinkPresentation.resolve(.besideSessions, in: context(browser: true)) == .besideSessions)
        #expect(LinkPresentation.resolve(.besideSessions, in: context(poppedOut: true)) == .visibleBrowser)
        #expect(LinkPresentation.resolve(.besideSessions, in: context(width: 999)) == .fullWidth)
        #expect(LinkPresentation.resolve(.fullWidth, in: context(browser: true)) == .fullWidth)
        #expect(LinkPresentation.resolve(.fullWidth, in: context(poppedOut: true)) == .visibleBrowser)
        // From the setting, a Browser already on screen is used as is.
        #expect(LinkPresentation.resolve(.fullWidth, in: context(browser: true), explicit: false) == .visibleBrowser)
        #expect(LinkPresentation.resolve(
            .besideSessions, in: context(browser: true, sessions: false), explicit: false) == .visibleBrowser)
        #expect(LinkPresentation.resolve(.fullWidth, in: context(), explicit: false) == .fullWidth)
        // The agent is driving: the link can't become the active tab, so it opens in the background.
        #expect(LinkPresentation.resolve(.automatic, in: context(browser: true, canActivate: false)) == .background)
        #expect(LinkPresentation.resolve(.fullWidth, in: context(canActivate: false)) == .background)
        #expect(LinkPresentation.resolve(.besideSessions, in: context(canActivate: false)) == .background)
        #expect(LinkPresentation.resolve(.background, in: context(canActivate: false)) == .background)
    }

    @Test func clickModifiers() {
        #expect(LinkDisposition.forClick([]) == nil)
        #expect(LinkDisposition.forClick(.command) == .background)
        #expect(LinkDisposition.forClick(.shift) == .fullWidth)
        #expect(LinkDisposition.forClick(.option) == .besideSessions)
        #expect(LinkDisposition.forClick([.command, .shift]) == .fullWidth)
        #expect(LinkDisposition.forClick(.capsLock) == nil)
        // The terminal needs ⌘ just to click a link.
        #expect(LinkDisposition.forClick(.command, inTerminal: true) == nil)
        #expect(LinkDisposition.forClick([.command, .option], inTerminal: true) == .besideSessions)
    }

    @Test func placingBrowserBesideSessionsKeepsSessionsAndFocus() {
        var single = SpaceLayout()
        single.place(.browser, beside: .sessions)
        #expect(single.visible == [.sessions, .browser] && single.focused == .sessions)

        var withBoard = SpaceLayout()
        withBoard.split(with: .board)
        withBoard.activate(.sessions)
        withBoard.place(.browser, beside: .sessions)
        #expect(withBoard.visible == [.sessions, .browser] && withBoard.focused == .sessions)

        var sessionsOnRight = SpaceLayout()
        sessionsOnRight.split(with: .board, onLeft: true)
        sessionsOnRight.place(.browser, beside: .sessions)
        #expect(sessionsOnRight.visible == [.browser, .sessions] && sessionsOnRight.focused == .sessions)

        var maximized = SpaceLayout()
        maximized.split(with: .board)
        maximized.activate(.sessions)
        maximized.maximize()
        maximized.place(.browser, beside: .sessions)
        #expect(maximized.visible == [.sessions, .browser])
    }

    @Test func linkMadeLayoutReturnsOnlyWhileUntouched() {
        let before = SpaceLayout()
        var applied = before
        applied.place(.browser, beside: .sessions)
        let first = UUID(), second = UUID()
        let pending = LinkLayoutReturn(restore: before, applied: applied, tabIDs: [first, second])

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
        let original = SpaceLayout()
        var beside = original
        beside.place(.browser, beside: .sessions)
        let first = UUID(), second = UUID(), third = UUID()

        // A link into a Browser that was already showing isn't tracked.
        #expect(LinkLayoutReturn.after(nil, before: beside, now: beside, adding: first) == nil)

        let split = try #require(LinkLayoutReturn.after(nil, before: original, now: beside, adding: first))
        #expect(split.restore == original && split.tabIDs == [first])

        // Another link into the same split joins it.
        let joined = try #require(LinkLayoutReturn.after(split, before: beside, now: beside, adding: second))
        #expect(joined.tabIDs == [first, second])

        // Going full width from there still returns to the original single pane.
        var full = beside
        full.keep(.browser)
        let widened = try #require(LinkLayoutReturn.after(joined, before: beside, now: full, adding: third))
        #expect(widened.restore == original && widened.tabIDs == [first, second, third])

        // Once the person rearranged things, a stale return doesn't carry over.
        var swapped = beside
        swapped.swapSides()
        let fresh = try #require(LinkLayoutReturn.after(split, before: swapped, now: full, adding: third))
        #expect(fresh.restore == swapped && fresh.tabIDs == [third])
    }

    @Test @MainActor func webLinksCheckTheCurrentPreferenceAndPreserveTheDisposition() {
        var enabled = false
        var calls: [LinkDisposition?] = []
        let page = URL(string: "https://example.org/page")!
        let links = WebLinks(enabled: { enabled }, session: { url, disposition in
            #expect(url == page)
            calls.append(disposition)
            return true
        })
        #expect(!links.openInPcode(page))
        enabled = true
        #expect(!links.openInPcode(URL(fileURLWithPath: "/tmp/example.md")))
        #expect(!links.openInPcode(URL(string: "mailto:hello@example.org")!))
        #expect(!links.openInPcode(URL(string: "https:missing-host")!))
        #expect(links.openInPcode(page))
        let handled = links.openInPcode(page, disposition: .background)
        #expect(handled)
        #expect(calls == [nil, .background])
    }

    @Test @MainActor func peekMarkdownClickUsesTheEnclosingLinkHandler() throws {
        var opened: [URL] = []
        let links = WebLinks(enabled: { true }, session: { url, _ in
            opened.append(url)
            return true
        })
        let reader = MarkdownReaderView(
            markdown: "[Example](https://example.org/page)", typography: Typography.shared.snapshot,
            surfaceBackground: .white, foregroundColor: .black, isDark: false,
            embedInScrollView: false, onCopyCode: { _ in })
            .pcodeWebLinks(links)
        let host = NSHostingView(rootView: reader)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        func findProse(_ view: NSView) -> SelectableProseView? {
            if let prose = view as? SelectableProseView { return prose }
            for child in view.subviews {
                if let prose = findProse(child) { return prose }
            }
            return nil
        }
        let prose = try #require(findProse(host))
        let block = try #require(prose.subviews.compactMap { $0 as? TextKit2BlockView }.first)
        let rect = try #require(block.boundingRect(forUTF16: NSRange(location: 0, length: 7)))
        let point = block.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        func click(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
        }
        prose.mouseDown(with: try click(.leftMouseDown))
        prose.mouseUp(with: try click(.leftMouseUp))
        #expect(opened == [URL(string: "https://example.org/page")!])
    }

    @Test func sessionLinksSettingRoundTripsAndDefaults() throws {
        var settings = BrowserSettings()
        #expect(settings.sessionLinks == .automatic)
        settings.sessionLinks = .browser
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(BrowserSettings.self, from: data).sessionLinks == .browser)
        let beside = Data(#"{"openLinksIn":"pcode","sessionLinks":"beside"}"#.utf8)
        #expect(try JSONDecoder().decode(BrowserSettings.self, from: beside).sessionLinks == .beside)
        let legacySidepanel = Data(#"{"openLinksIn":"pcode","sessionLinks":"sidepanel"}"#.utf8)
        #expect(try JSONDecoder().decode(BrowserSettings.self, from: legacySidepanel).sessionLinks == .automatic)
        let legacy = Data(#"{"openLinksIn":"pcode","sessionLinks":"bogus"}"#.utf8)
        #expect(try JSONDecoder().decode(BrowserSettings.self, from: legacy).sessionLinks == .automatic)
        #expect(SessionLinkMode.automatic.disposition == .automatic)
        #expect(SessionLinkMode.browser.disposition == .fullWidth)
    }
}
