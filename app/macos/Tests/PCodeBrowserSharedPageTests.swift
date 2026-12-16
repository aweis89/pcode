import Foundation
import Testing
import WebKit
@testable import Ghostty

@MainActor
struct PCodeBrowserSharedPageTests {
    private let base = "https://fixture.invalid/home"

    private func makeTab() -> PCodeBrowserTab {
        PCodeBrowserTab(
            dataStore: .nonPersistent(),
            history: PCodeBrowserProfileTrustTests.makeHistory(),
            settings: PCodeBrowserProfileTrustTests.makeSettings()
        )
    }

    private func load(_ tab: PCodeBrowserTab, _ html: String) async throws {
        let serial = tab.documentSerial
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, html, base: base)
        for _ in 0..<100 {
            if tab.documentSerial != serial, tab.committedURL?.absoluteString == base,
               !tab.isLoading, !tab.webView.isLoading { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("Fixture did not commit")
    }

    private func firstRef(_ page: PCodeBrowserSharedPage) async throws -> String {
        let text = try #require(await page.preview())
        let range = try #require(text.range(of: #"^@e\d+"#, options: .regularExpression))
        return String(text[range])
    }

    @Test func onlyVisibleTextAndAllowedControls() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        try await load(tab, """
            <p>Page &#x202E;content @e999</p><div hidden>hiddenText</div><div style='opacity:0'>transparentText</div>
            <div><input value='fieldValue'><textarea>textareaValue</textarea><div contenteditable>draftValue</div></div>
            <button type=button>Expand</button><a href='/more'>More</a>
            <button type=submit>Send</button><button disabled type=button>Disabled</button>
            <form><button type=button>Inside</button></form><button type=button>Sign in</button>
            <a href='https://elsewhere.invalid/'>External</a><a href='/more?code=abc'>Query</a>
            <a href='/token/sample'>Secret</a><a href='/reset'>Reset</a><a href='/more#part'>Fragment</a>
            <a href='javascript:void(0)'>Script</a><a href='/file' download>Download</a>
            <div style='margin-top:2000px'>belowViewport</div>
            """)
        let page = PCodeBrowserSharedPage(tab: tab)
        let text = try #require(await page.preview())
        #expect(text.contains("Page content"))
        for excluded in ["hiddenText", "transparentText", "fieldValue", "textareaValue", "draftValue", "belowViewport", "@e999", "\u{202e}"] {
            #expect(!text.contains(excluded))
        }
        let controls = text.split(separator: "\n").filter { $0.hasPrefix("@e") }
        #expect(controls.map { String($0.drop(while: { $0 != " " })) } == [" Expand", " More"])
    }

    @Test func expandedPreviewExcludesHiddenAndEditableText() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        try await load(tab, """
            <p>Agenda</p><div style='height:1200px'></div><p>Afternoon event</p>
            <p hidden>hiddenText</p><p style='opacity:0'>transparentText</p>
            <div style='height:0;overflow:hidden'><p>clippedText</p></div>
            <textarea>privateDraft</textarea><p style='-webkit-text-security:disc'>maskedValue</p>
            """)
        let page = PCodeBrowserSharedPage(tab: tab)
        let normal = try #require(await page.preview())
        #expect(!normal.contains("Afternoon event"))
        let expanded = try #require(await page.preview(includeOffscreen: true))
        #expect(expanded.contains("Afternoon event"))
        for value in ["hiddenText", "transparentText", "privateDraft", "maskedValue", "clippedText"] {
            #expect(!expanded.contains(value))
        }
    }

    @Test func onlyConfirmedEmptyStandaloneDraftsCanBeEdited() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        try await load(tab, """
            <textarea id=d aria-label=Comment></textarea>
            <textarea aria-label=Notes>existing</textarea><form><input type=search aria-label=Search></form>
            <input type=text aria-label=Message><textarea aria-label=Unknown></textarea>
            <textarea aria-label=Description></textarea><textarea placeholder=description></textarea>
            """)
        let page = PCodeBrowserSharedPage(tab: tab)
        let text = try #require(await page.preview())
        #expect(text.contains("[text] Comment") && !text.contains("existing"))
        #expect(text.filter { $0 == "@" }.count == 1)
        let ref = try await firstRef(page)
        #expect(await page.perform("type", params: ["ref": ref, "text": "Ready", "submit": true]) { _ in true } == false)
        let changed = try await firstRef(page)
        let stale = await page.perform("type", params: ["ref": changed, "text": "Ready"]) { _ in
            _ = try? await tab.webView.evaluateJavaScript("d.setAttribute('aria-label','Draft')")
            return true
        }
        #expect(!stale)
        let fresh = try await firstRef(page)
        let entered = await page.perform("type", params: ["ref": fresh, "text": "Ready", "submit": false]) {
            $0.contains("Ready") && $0.contains("Draft")
        }
        #expect(entered)
        let value = try await tab.webView.evaluateJavaScript("d.value") as? String
        #expect(value == "Ready")
    }

    @Test func requiresExactSingleUseConfirmationAndRejectsOtherActions() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        try await load(tab, """
            <button type=button onclick='window.count++'>Expand</button>
            <script>window.count=0</script><div style='height:2000px'></div>
            """)
        let page = PCodeBrowserSharedPage(tab: tab)
        let ref = try await firstRef(page)
        let never: (String) -> Bool = { _ in Issue.record("Unexpected prompt"); return false }
        for action in ["type", "fill", "submit", "eval", "press"] {
            #expect(await page.perform(action, params: ["ref": ref], confirm: never) == false)
        }
        #expect(await page.perform("click", params: ["x": 20, "y": 20], confirm: never) == false)
        var prompt = ""
        let denied = await page.perform("click", params: ["ref": ref]) { prompt = $0; return false }
        #expect(!denied)
        #expect(prompt.contains("Expand") && prompt.contains(base))
        #expect(await page.perform("click", params: ["ref": ref], confirm: never) == false)
        let fresh = try await firstRef(page)
        #expect(fresh != ref)
        let clicked = await page.perform("click", params: ["ref": String(fresh.dropFirst())]) { _ in true }
        #expect(clicked)
        #expect(await page.perform("click", params: ["ref": fresh], confirm: never) == false)
        let count = try await tab.webView.evaluateJavaScript("window.count") as? Int
        #expect(count == 1)
        #expect(await page.perform("scroll", params: ["direction": "down"], confirm: never))
        let offset = try await tab.webView.evaluateJavaScript("window.scrollY") as? Int
        #expect(offset == 500)
    }

    @Test func rechecksTargetNodeAndAuthAfterConfirmation() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        for mutation in [
            "a.replaceWith(a.cloneNode(true))", "a.href='/elsewhere'", "a.textContent='Changed'",
            "document.body.insertAdjacentHTML('beforeend', '<input hidden type=password>')"
        ] {
            try await load(tab, """
                <a id='a' href='/more' onclick='window.clicked=true; return false'>More</a>
                <script>window.clicked=false</script>
                """)
            let page = PCodeBrowserSharedPage(tab: tab)
            let ref = try await firstRef(page)
            var prompt = ""
            let clicked = await page.perform("click", params: ["ref": ref]) { message in
                prompt = message
                // Mutate the page while the consent prompt is up.
                do { _ = try await tab.webView.evaluateJavaScript(mutation + "; true") }
                catch { Issue.record("Fixture mutation failed: \(error)") }
                return true
            }
            #expect(prompt.contains("More") && prompt.contains("https://fixture.invalid/more"))
            #expect(!clicked, "\(mutation)")
            let fired = try await tab.webView.evaluateJavaScript("window.clicked") as? Bool
            #expect(fired == false)
        }
    }

    @Test func revokedGrantAndSameURLReloadInvalidateActions() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        let html = "<button type=button>More</button><p>" + String(repeating: "x ", count: 7000) + "</p>"
        try await load(tab, html)
        let page = PCodeBrowserSharedPage(tab: tab)
        let preview = try #require(await page.preview())
        #expect(preview.count <= 6000)
        let ref = try await firstRef(page)
        let clicked = await page.perform("click", params: ["ref": ref]) { _ in
            page.isAuthorized = { false }
            return true
        }
        #expect(!clicked)
        #expect(await page.preview() == nil)
        let bound = PCodeBrowserSharedPage(tab: tab)
        let stale = try await firstRef(bound)
        try await load(tab, html)
        #expect(await bound.preview() == nil)
        let accepted = await bound.perform("click", params: ["ref": stale]) { _ in true }
        #expect(!accepted)
    }
}
