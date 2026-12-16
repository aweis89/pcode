import AppKit
import CryptoKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

/// Opt-in real publisher packages, never the user's installed extensions. See dev/login-benchmark.md.
@MainActor
@Suite(.serialized)
struct PCodeBrowserExtensionAuditTests {
    // These tests auto-approve only the exact packages reviewed for the synthetic profile.
    private static let digests = [
        "vimium-ff": "131e2a67580e7ae9125ab19781159e61409fac47b441fc2782aab76396ead196",
        "ublock-origin": "5ffd52b863d5a02a639423e90252f7a7f8866c5599e360970f4d1f69dfc4b74a",
        "ublock-origin-lite": "8764064b6a9afd0dd54d63a55d69c3ce7659eab116732d3e5a6982cf1d82c461",
        "darkreader": "3706da506ffde8c9f1d4da6bf75b63652d2a2745a597675a598a2e01c397fe3d",
        "refined-github-": "3890808f28b1cef2dfe1c0f90434a4bdd0f97b4dd0023fb6b42b2689a4dcd2d5",
        "tranquility-1": "0effa816ae196eca8f2403c62738b182e6e7ce26477bafda8f27d3f958996330",
    ]

    @available(macOS 15.4, *)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PCODE_EXTENSION_AUDIT"]?.isEmpty == false),
          arguments: digests.keys.sorted())
    func publisherBuild(_ slug: String) async throws {
        let root = try #require(ProcessInfo.processInfo.environment["PCODE_EXTENSION_AUDIT"])
        let bytes = try Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent(slug + ".xpi"))
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        try #require(Self.digests[slug] == hash)
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        let source = copy.appendingPathComponent(slug + ".xpi")
        try bytes.write(to: source)
        let settings = PCodeBrowserSettingsStore(defaults: PCodeBrowserExtensionTests.makeDefaults())
        let profile = try #require(settings.addProfile(name: "Audit"))
        defer { settings.deleteProfile(profile.id) }
        settings.setDefaultProfile(profile.id, forProject: "/proj")
        settings.setContentBlockingEnabled(false)
        let host = PCodeBrowserExtensionTests.makeHost(directory: copy)
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let tab = store.activeTab
        try #require(tab.historyProfileID == profile.id)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = tab.webView
        PCodeTestDisplay.show(panel)
        defer { panel.orderOut(nil) }
        let controller = try #require(tab.webView.configuration.webExtensionController)
        let server = try await LocalHTTPServer(pages: ["/": "<p>Local</p>", "/control.js": "control", "/vendor/doubleclick.min.js": "ad"])
        defer { server.stop() }
        let blocking = slug.hasPrefix("ublock-")
        let base = slug == "refined-github-" ? "https://github.com/example/project/issues/1" : "https://fixture.invalid/article"
        let paragraph = String(repeating: "The sample article covers local browser testing. This sentence is part of the main story. ", count: 6)
        let html = """
        <!doctype html><title>Audit article</title><body class="logged-in" style="background:white;color:black">
        <nav>Navigation marker</nav><main id="js-repo-pjax-container"><article>
        <h1 class="js-issue-title">Follow up on #123</h1>
        <p>Article marker</p>\(String(repeating: "<p>\(paragraph)</p>", count: 6))</article></main></body>
        """
        func load() async throws {
            if blocking {
                tab.open(URL(string: "http://127.0.0.1:\(server.port)/")!)
                await tab.waitForPageToSettle()
            } else {
                try await PCodeBrowserProfileTrustTests.loadAsUser(tab, html, base: base)
            }
        }
        func probe() async throws -> String {
            let script: String
            switch slug {
            case "vimium-ff":
                // Vimium ignores script-generated keyboard events. Deliver only to
                // this fixture on the private display, not through the global queue.
                try #require(panel.screen == PCodeTestDisplay.screen && panel.screen != nil)
                panel.makeFirstResponder(tab.webView)
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                        context: nil, characters: "j", charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38))
                    if type == .keyDown { tab.webView.keyDown(with: event) } else { tab.webView.keyUp(with: event) }
                }
                try await Task.sleep(for: .milliseconds(600))
                script = "return String(window.scrollY>0)"
            case "darkreader":
                script = "return [document.documentElement.dataset.darkreaderScheme, getComputedStyle(document.body).backgroundColor].join('|')"
            case "refined-github-":
                script = "return [document.documentElement.hasAttribute('refined-github'), document.querySelector('.js-issue-title a')?.pathname].join('|')"
            case "tranquility-1":
                script = "return [!!document.querySelector('.tranquility_container'),document.body.innerText.includes('main story'),document.body.innerText.includes('Navigation marker')].join('|')"
            default:
                script = """
                async function fetchPath(path) {
                    try { return await (await fetch(path, {cache:'no-store'})).text() } catch { return 'blocked' }
                }
                return [await fetchPath('/control.js'),await fetchPath('/vendor/doubleclick.min.js')].join('|')
                """
            }
            return try await tab.webView.callAsyncJavaScript(script, contentWorld: .page) as? String ?? "unknown"
        }
        try await load()
        let before = try await probe()
        let id = try #require(try await host.install(from: source, profileID: profile.id, window: nil))
        let context = try #require(controller.extensionContexts.first { $0.uniqueIdentifier == id })
        if slug == "ublock-origin-lite" {
            // Even after this completes and hasContentModificationRules is true,
            // WebKit can still miss the cold request. Never assume readiness.
            try await context.loadBackgroundContent()
        } else {
            try await Task.sleep(for: .seconds(3))
        }
        store.selectTab(tab.id)
        try await load()
        try await Task.sleep(for: .seconds(2))
        if slug == "tranquility-1" {
            tab.performExtensionAction(context)
            try await Task.sleep(for: .seconds(2))
        }
        let after = try await probe()
        // Large declarative rulesets may not be ready when the first tab opens.
        // Keep the cold result and test again on fresh documents, even on a miss.
        var samples = [after]
        if blocking {
            for _ in 0..<3 {
                try await Task.sleep(for: .seconds(6))
                try await load()
                samples.append(try await probe())
            }
        }
        let version = context.webExtension.version ?? "?"
        let evidence = "\(slug) \(version): \(before) -> \(samples)"
        await host.setEnabled(false, id: id, profileID: profile.id, window: nil)
        try await load()
        try await Task.sleep(for: .seconds(2))
        let disabled = try await probe()
        #expect(disabled == before, "Disabling should restore baseline: \(evidence)")
        switch slug {
        case "vimium-ff":
            #expect(before == "false" && after == "true", "\(evidence)")
        case "darkreader":
            #expect(before == "|rgb(255, 255, 255)" && after.hasPrefix("dark|") && !after.hasSuffix("rgb(255, 255, 255)"), "\(evidence)")
        case "refined-github-":
            #expect(before == "false|" && after == "true|/example/project/issues/123", "\(evidence)")
        case "tranquility-1":
            #expect(before == "false|true|true" && after == "true|true|false", "\(evidence)")
        case "ublock-origin":
            try #require(before == "control|ad" && samples.allSatisfy { ["control|ad", "control|blocked"].contains($0) })
            withKnownIssue("Full uBlock does not block the EasyList fixture") {
                #expect(samples.allSatisfy { $0 == "control|blocked" }, "\(evidence)")
            }
        case "ublock-origin-lite":
            try #require(before == "control|ad" && ["control|ad", "control|blocked"].contains(after))
            withKnownIssue("Lite sometimes misses the cold request", isIntermittent: true) {
                #expect(after == "control|blocked", "\(evidence)")
            }
            #expect(samples.dropFirst().allSatisfy { $0 == "control|blocked" }, "\(evidence)")
        default:
            Issue.record("No functional check for \(slug)")
        }
    }
}
