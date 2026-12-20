import Foundation
import Testing
import WebKit
@testable import Ghostty

struct PCodeBrowserFilterListTests {
    private typealias Converter = PCodeBrowserFilterRuleConverter

    private static func makeTempDirectory(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private static func waitUntil(timeoutSeconds: Double = 15, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// A mutable value tests can change between blocker reloads.
    private final class Box<Value>: @unchecked Sendable {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    /// One example of every syntax the converter handles or deliberately skips.
    static let sampleList = """
        [Adblock Plus 2.0]
        ! Title: Sample
        ||ads.example.com^
        ||tracker.example^$third-party,image,domain=news.example|blog.example
        /banner/*/ad_$script,~third-party
        |https://cdn.example.net/pixel.gif|
        @@||ads.example.com/allowed.js$script
        @@||friendly.example^$document
        ##.ad-banner
        ##div[id^="sponsor-"]
        ##.promo:not(.keep)
        news.example##.sidebar-ad
        blog.example##.sidebar-ad
        ~shop.example##.generic-only
        ||mixed.example^$domain=a.example|~b.example
        news.example,~sub.news.example##.mixed
        /^https?:\\/\\/regex\\.example\\//
        ||redirect.example^$redirect=noopjs
        news.example#@#.ad-banner
        news.example##+js(set-constant, x, 1)
        news.example##.x:has-text(Sponsored)
        news.example##body:style(overflow: auto !important)
        ||ads.example.com^
        """

    // MARK: - Converter

    @Test func convertsNetworkRulesToWebKitTriggers() throws {
        let output = Converter.convert(Self.sampleList)
        let blocks = output.blocks.map(\.trigger)

        let domain = try #require(blocks.first { $0.urlFilter.contains("ads\\.example\\.com") })
        #expect(domain.urlFilter == Converter.domainAnchor + "ads\\.example\\.com" + Converter.separatorClass)
        #expect(domain.loadType == nil && domain.resourceType == nil)
        // The duplicate `||ads.example.com^` line collapses into one rule.
        #expect(blocks.filter { $0.urlFilter == domain.urlFilter }.count == 1)

        let tracker = try #require(blocks.first { $0.urlFilter.contains("tracker\\.example") })
        #expect(tracker.loadType == ["third-party"])
        #expect(tracker.resourceType == ["image"])
        #expect(tracker.ifDomain == ["*news.example", "*blog.example"])

        let path = try #require(blocks.first { $0.urlFilter.contains("banner") })
        #expect(path.urlFilter == "/banner/.*/ad_")
        #expect(path.loadType == ["first-party"])
        #expect(path.resourceType == ["script"])

        let anchored = try #require(blocks.first { $0.urlFilter.contains("pixel") })
        #expect(anchored.urlFilter == "^https://cdn\\.example\\.net/pixel\\.gif$")

        let exceptions = output.exceptions
        #expect(exceptions.allSatisfy { $0.action == .ignorePreviousRules })
        #expect(exceptions.contains { $0.trigger.urlFilter.contains("allowed\\.js") && $0.trigger.resourceType == ["script"] })
        #expect(exceptions.contains { $0.trigger.urlFilter == ".*" && $0.trigger.ifDomain == ["*friendly.example"] })
    }

    @Test func skipsWhatWebKitCannotExpress() {
        let output = Converter.convert(Self.sampleList)
        let all = output.ordered
        for absent in ["mixed", "regex", "redirect", "has-text", "set-constant", "overflow"] {
            #expect(!all.contains { "\($0)".contains(absent) }, "\(absent) should be skipped")
        }
        // mixed domain x2, regex, redirect, #@#, +js, :has-text, :style
        #expect(output.skipped == 8)
    }

    @Test func skipsUnsupportedOptionValuesAndScopedDocumentExceptions() {
        let list = """
            ||example.com^$removeparam=/^utm_$/
            ||example.com^$domain=/^example\\./
            ||example.com^$permissions=interest-cohort=()
            @@||example.com^$document,third-party
            """
        let output = Converter.convert(list)
        #expect(output.ruleCount == 0)
        #expect(output.skipped == 4)
    }

    @Test func convertsElementHidingAndGroupsGenericSelectors() throws {
        let output = Converter.convert(Self.sampleList)
        let hides = output.hides
        #expect(hides.allSatisfy { $0.action.type == "css-display-none" })

        // Simple generic selectors share one rule; functional pseudo-classes stay separate.
        let grouped = try #require(hides.first { $0.action.selector?.contains(".ad-banner") == true })
        #expect(grouped.action.selector == ".ad-banner, div[id^=\"sponsor-\"]")
        #expect(grouped.trigger.ifDomain == nil && grouped.trigger.unlessDomain == nil)
        #expect(hides.contains { $0.action.selector == ".promo:not(.keep)" && $0.trigger.ifDomain == nil })

        let siteSpecific = hides.filter { $0.action.selector == ".sidebar-ad" }
        #expect(siteSpecific.map(\.trigger.ifDomain) == [["*news.example"], ["*blog.example"]])
        #expect(hides.contains { $0.action.selector == ".generic-only" && $0.trigger.unlessDomain == ["*shop.example"] })
    }

    @Test func customRulesTreatBareHostsAsDomains() {
        let output = Converter.convert("example.org\n# not a rule\nsub.example.net", bareHostsAsDomains: true)
        #expect(output.blocks.map(\.trigger.urlFilter) == [
            Converter.domainAnchor + "example\\.org" + Converter.separatorClass,
            Converter.domainAnchor + "sub\\.example\\.net" + Converter.separatorClass,
        ])
        // Without the flag a bare host stays an ABP substring filter.
        #expect(Converter.convert("example.org").blocks.map(\.trigger.urlFilter) == ["example\\.org"])
    }

    @Test func rejectsPatternsThatWouldMatchEverything() {
        #expect(Converter.urlFilter(for: "*") == nil)
        #expect(Converter.urlFilter(for: "|") == nil)
        #expect(Converter.urlFilter(for: "a^") == nil)
        #expect(Converter.urlFilter(for: "ads|tracker") == nil)
        #expect(Converter.urlFilter(for: "||ad^") != nil)
    }

    @Test @MainActor
    func convertedSampleAndAssembledRulesCompileInWebKit() async throws {
        let dir = try Self.makeTempDirectory("filter-compile")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try #require(WKContentRuleListStore(url: dir))
        let rules = PCodeBrowserContentBlockingRules.assembledRules(
            lists: [Converter.convert(Self.sampleList)],
            custom: Converter.convert("example.org\n@@||ads.example.com^", bareHostsAsDomains: true)
        )
        let list = try await PCodeBrowserContentBlocker.compile(
            in: store, identifier: "test.assembled", json: PCodeBrowserContentBlockingRules.encode(rules))
        #expect(list.identifier == "test.assembled")
    }

    // MARK: - Assembly

    @Test func assemblyOrdersCustomAfterListsAndSafeguardsLast() throws {
        let list = Converter.convert("||list-block.example^\n@@||list-allow.example^")
        let custom = Converter.convert("custom-block.example\n@@||custom-allow.example^", bareHostsAsDomains: true)
        let rules = PCodeBrowserContentBlockingRules.assembledRules(lists: [list], custom: custom)
        let filters = rules.map(\.trigger.urlFilter)
        func index(_ needle: String) throws -> Int {
            try #require(filters.firstIndex { $0.contains(needle) })
        }
        let bundledCount = PCodeBrowserContentBlockingRules.bundledRules().count
        #expect(Array(rules.prefix(bundledCount)) == PCodeBrowserContentBlockingRules.bundledRules())
        #expect(try index("list-block") < index("list-allow"))
        #expect(try index("list-allow") < index("custom-block"))
        #expect(try index("custom-block") < index("custom-allow"))
        let safeguards = PCodeBrowserContentBlockingRules.loopbackSafeguards()
        #expect(Array(rules.suffix(safeguards.count)) == safeguards)
    }

    @Test func assemblyTrimsListHidesFirstToStayUnderWebKitCap() {
        let cap = PCodeBrowserContentBlockingRules.maxRuleCount
        var big = Converter.Output()
        let block = PCodeContentRule(trigger: PCodeContentRuleTrigger(urlFilter: "x"), action: .block)
        let hide = PCodeContentRule(trigger: PCodeContentRuleTrigger(urlFilter: ".*"), action: .hide(".x"))
        big.blocks = Array(repeating: block, count: cap - 1_000)
        big.hides = Array(repeating: hide, count: 5_000)
        let custom = Converter.convert("custom.example", bareHostsAsDomains: true)
        let rules = PCodeBrowserContentBlockingRules.assembledRules(lists: [big], custom: custom)
        #expect(rules.count == cap)
        #expect(rules.filter { $0 == block }.count == cap - 1_000)
        #expect(rules.contains(custom.blocks[0]))
    }

    @Test func assemblyCapsOversizedCustomRulesToWebKitLimit() {
        let cap = PCodeBrowserContentBlockingRules.maxRuleCount
        var huge = Converter.Output()
        let block = PCodeContentRule(trigger: PCodeContentRuleTrigger(urlFilter: "x"), action: .block)
        huge.blocks = Array(repeating: block, count: cap + 500)
        let rules = PCodeBrowserContentBlockingRules.assembledRules(lists: [], custom: huge)
        #expect(rules.count == cap)
        let safeguards = PCodeBrowserContentBlockingRules.loopbackSafeguards()
        #expect(Array(rules.suffix(safeguards.count)) == safeguards)
    }

    // MARK: - Settings

    @Test @MainActor
    func settingsDefaultSubscriptionsAndPersistCustomRules() throws {
        let scratch = PCodeScratchDefaults("filter-list-settings")
        defer { scratch.remove() }

        let legacy = try JSONDecoder().decode(
            PCodeBrowserSettings.self,
            from: Data(#"{"contentBlocking":{"enabled":true,"allowlistedHosts":["example.com"]}}"#.utf8))
        #expect(legacy.contentBlocking.filterLists == PCodeBrowserFilterList.enabledByDefault)
        #expect(legacy.contentBlocking.customRules.isEmpty)
        #expect(legacy.contentBlocking.allowlistedHosts == ["example.com"])

        let unknown = try JSONDecoder().decode(
            PCodeBrowserContentBlocking.self,
            from: Data(#"{"enabledFilterLists":["retired-list","easyprivacy"]}"#.utf8))
        #expect(unknown.filterLists == [.easyPrivacy])

        let store = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        store.setFilterList(.cookieNotices, enabled: true)
        store.setFilterList(.easyList, enabled: false)
        store.setCustomContentRules("example.org")
        let reloaded = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        #expect(reloaded.contentBlocking.filterLists == [.easyPrivacy, .cookieNotices])
        #expect(reloaded.contentBlocking.customRules == "example.org")
    }

    // MARK: - Subscriptions

    @Test @MainActor
    func updateStoresValidListsAndRejectsOtherDownloads() async throws {
        let dir = try Self.makeTempDirectory("filter-lists")
        defer { try? FileManager.default.removeItem(at: dir) }
        let bodies = Box<[URL: String]>([
            PCodeBrowserFilterList.easyList.url: "[Adblock Plus 2.0]\n||ads.example.com^\n",
            PCodeBrowserFilterList.easyPrivacy.url: "<html>captive portal</html>",
        ])
        let store = PCodeBrowserFilterListStore(directory: dir, autoRefresh: false, fetch: { url in
            Data((bodies.value[url] ?? "").utf8)
        })

        #expect(await store.update([.easyList, .easyPrivacy]))
        #expect(FileManager.default.fileExists(atPath: store.fileURL(for: .easyList).path))
        #expect(!FileManager.default.fileExists(atPath: store.fileURL(for: .easyPrivacy).path))
        #expect(store.status[.easyList]?.lastUpdated != nil)
        #expect(store.status[.easyList]?.error == nil)
        #expect(store.status[.easyPrivacy]?.error != nil)

        // Same content again: fresh, but nothing changed so nothing recompiles.
        #expect(await store.update([.easyList]) == false)
    }

    @Test @MainActor
    func updateDeduplicatesLists() async throws {
        let dir = try Self.makeTempDirectory("filter-dedup")
        defer { try? FileManager.default.removeItem(at: dir) }
        let calls = Box(0)
        let store = PCodeBrowserFilterListStore(directory: dir, autoRefresh: false, fetch: { _ in
            calls.value += 1
            return Data("[Adblock Plus 2.0]\n||ads.example^\n".utf8)
        })
        #expect(await store.update([.easyList, .easyList]))
        #expect(calls.value == 1)
    }

    @Test @MainActor
    func attachReactsToSettingsChangesDespitePublishedWillSet() async throws {
        let scratch = PCodeScratchDefaults("filter-list-attach")
        defer { scratch.remove() }
        let listDir = try Self.makeTempDirectory("filter-attach-lists")
        defer { try? FileManager.default.removeItem(at: listDir) }
        let ruleDir = try Self.makeTempDirectory("filter-attach-rules")
        defer { try? FileManager.default.removeItem(at: ruleDir) }
        let ruleStore = try #require(WKContentRuleListStore(url: ruleDir))

        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        settings.setFilterList(.easyList, enabled: false)
        settings.setFilterList(.easyPrivacy, enabled: false)

        let fetched = Box<[URL]>([])
        let filterLists = PCodeBrowserFilterListStore(directory: listDir, autoRefresh: false, fetch: { url in
            fetched.value.append(url)
            return Data("[Adblock Plus 2.0]\n||cookie-banner.example^\n".utf8)
        })
        let blocker = PCodeBrowserContentBlocker(store: ruleStore, cleanupPrefix: nil) {
            filterLists.ruleSource(for: settings.contentBlocking)
        }
        filterLists.attach(to: blocker, settings: settings)

        let initial = try #require(await blocker.loadRuleList())
        #expect(initial.identifier == PCodeBrowserContentBlocker.defaultIdentifier)

        // Editing custom rules must recompile with the new rules, not the pre-willSet state.
        settings.setCustomContentRules("custom-block.example")
        let afterCustom = try #require(await blocker.loadRuleList())
        #expect(afterCustom.identifier != initial.identifier)

        // Enabling a filter list must trigger a download and subsequent recompile.
        settings.setFilterList(.cookieNotices, enabled: true)
        let downloaded = await Self.waitUntil {
            filterLists.status[.cookieNotices]?.lastUpdated != nil
                && blocker.compiledRuleList?.identifier != afterCustom.identifier
        }
        #expect(downloaded)
        #expect(fetched.value == [PCodeBrowserFilterList.cookieNotices.url])
    }

    @Test @MainActor
    func ruleSourceIdentifierTracksInputs() async throws {
        let dir = try Self.makeTempDirectory("filter-source")
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = Box("[Adblock Plus 2.0]\n||one.example^\n")
        let store = PCodeBrowserFilterListStore(directory: dir, autoRefresh: false, fetch: { _ in Data(body.value.utf8) })
        var policy = PCodeBrowserContentBlocking(enabledFilterLists: ["easylist"])

        func identifier() async -> String {
            let source = store.ruleSource(for: policy)
            return await Task.detached { source.prepare().identifier }.value
        }

        // Nothing downloaded and no custom rules: just the bundled rules.
        #expect(await identifier() == PCodeBrowserContentBlocker.defaultIdentifier)

        await store.update([.easyList])
        let first = await identifier()
        #expect(first != PCodeBrowserContentBlocker.defaultIdentifier)
        #expect(first.hasPrefix(PCodeBrowserContentBlocker.defaultIdentifier + "."))
        #expect(await identifier() == first)

        body.value = "[Adblock Plus 2.0]\n||two.example^\n"
        await store.update([.easyList])
        let second = await identifier()
        #expect(second != first)

        policy.customRules = "example.org"
        #expect(await identifier() != second)

        policy.enabledFilterLists = []
        policy.customRules = ""
        #expect(await identifier() == PCodeBrowserContentBlocker.defaultIdentifier)
    }

    // MARK: - Blocker Reloads

    @Test @MainActor
    func reloadSwapsRecompiledListIntoAttachedTabs() async throws {
        let scratch = PCodeScratchDefaults("filter-list-reload")
        defer { scratch.remove() }
        let dir = try Self.makeTempDirectory("filter-reload-store")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ruleStore = try #require(WKContentRuleListStore(url: dir))

        let custom = Box("")
        let blocker = PCodeBrowserContentBlocker(store: ruleStore, cleanupPrefix: "test.reload.") {
            let rules = custom.value
            return .fixed(identifier: "test.reload.\(rules.hashValue)") {
                PCodeBrowserContentBlockingRules.encode(PCodeBrowserContentBlockingRules.assembledRules(
                    lists: [], custom: PCodeBrowserFilterRuleConverter.convert(rules, bareHostsAsDomains: true)))
            }
        }
        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        defer { tab.teardown() }
        _ = tab.webView

        let first = try #require(await blocker.loadRuleList())
        #expect(tab.attachedContentRuleList === first)
        let reloadsBefore = tab.contentBlockingReloadCount

        custom.value = "custom.example"
        blocker.reload()
        let second = try #require(await blocker.loadRuleList())
        #expect(second !== first)
        #expect(await Self.waitUntil { tab.attachedContentRuleList === second })
        #expect(tab.isContentBlockingActive)
        // New rules apply from the next load; swapping them in never reloads the page.
        #expect(tab.contentBlockingReloadCount == reloadsBefore)

        // Reloading with unchanged inputs keeps the same list without recompiling.
        let compiles = blocker.compileCount
        blocker.reload()
        #expect(await blocker.loadRuleList() === second)
        #expect(blocker.compileCount == compiles)
    }

    @Test @MainActor
    func failedCompileFallsBackToBundledRules() async throws {
        let dir = try Self.makeTempDirectory("filter-fallback-store")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ruleStore = try #require(WKContentRuleListStore(url: dir))
        let errors = Box<[String?]>([])
        let blocker = PCodeBrowserContentBlocker(store: ruleStore, cleanupPrefix: nil) {
            PCodeBrowserContentRuleSource(
                prepare: { .init(identifier: "test.broken", json: { #"[{"trigger":{"url-filter":"(("},"action":{"type":"block"}}]"# }) },
                fallback: .init(identifier: "test.fallback", json: { PCodeBrowserContentBlockingRules.json })
            )
        }
        blocker.onLoadFinished = { errors.value.append($0) }
        let list = try #require(await blocker.loadRuleList())
        #expect(list.identifier == "test.fallback")
        #expect(blocker.lastError != nil)
        #expect(errors.value.count == 1 && errors.value[0] != nil)
    }

    @Test @MainActor
    func reloadRecoversAfterTotalCompileFailure() async throws {
        let dir = try Self.makeTempDirectory("filter-fail-recover")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ruleStore = try #require(WKContentRuleListStore(url: dir))
        let broken = Box(true)
        let blocker = PCodeBrowserContentBlocker(store: ruleStore, cleanupPrefix: nil) {
            if broken.value {
                return .fixed(identifier: "test.broken-only") {
                    #"[{"trigger":{"url-filter":"(("},"action":{"type":"block"}}]"#
                }
            }
            return .fixed(identifier: "test.recovered") { PCodeBrowserContentBlockingRules.json }
        }

        #expect(await blocker.loadRuleList() == nil)
        let error = try #require(blocker.lastError)
        #expect(!error.contains("built-in"))

        broken.value = false
        blocker.reload()
        #expect(blocker.isLoading)
        let recovered = try #require(await blocker.loadRuleList())
        #expect(recovered.identifier == "test.recovered")
        #expect(blocker.lastError == nil)
    }
}
