import Foundation
import Testing
@testable import Ghostty

@MainActor
struct PCodeGlobalBrowserTests {
    @Test func displayTitleAndSubtitleDefaults() {
        let browser = PCodeGlobalBrowser()
        defer { browser.store.teardown() }

        #expect(browser.displayTitle == "Browser")
        #expect(browser.displaySubtitle == nil)

        browser.customName = "Docs"
        #expect(browser.displayTitle == "Docs")

        browser.customName = "   "
        #expect(browser.displayTitle == "Browser")

        browser.store.newTab()
        #expect(browser.displaySubtitle == "2 tabs")
    }

    @Test func browserStoreTeardownAndFreshState() {
        let browser = PCodeGlobalBrowser(customName: "Staging")
        defer { browser.store.teardown() }

        #expect(browser.boundPaneID == nil)
        #expect(browser.boundPane == nil)
        #expect(browser.displayTitle == "Staging")
        #expect(browser.store.tabs.count == 1)
    }
}
