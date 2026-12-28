import Foundation
import Testing
import WebKit
#if os(iOS)
@testable import PcodeMobile
#else
@testable import Pcode
#endif

/// What a page an agent made may do. Both apps run this, since both show pages.
@MainActor struct WebPageRulesTests {
    @Test func aPageRunsItsScriptsButReachesNothingElse() async throws {
        let page = Data("""
            <!doctype html><meta charset="utf-8"><title>é</title><body><script>
            const refused = [], tries = ['https://example.com/a', 'http://127.0.0.1:9/', 'file:///etc/hosts'];
            document.addEventListener('securitypolicyviolation', e => {
                refused.push(e.effectiveDirective);
                if (refused.length === tries.length + 1) window.refused = refused.sort().join(' ');
            });
            tries.forEach(url => fetch(url).catch(() => {}));
            new Image().src = 'https://example.com/leak.png';
            window.facts = [document.title, typeof RTCPeerConnection].join(' ');
            </script>
            """.utf8)
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 300), configuration: WebPage.configuration(serving: page))
        var hasFailed = false
        WebPage.load(in: view) { hasFailed = true }
        #expect(try await answer("window.refused", from: view) == "connect-src connect-src connect-src img-src")
        #expect(try await answer("window.facts", from: view) == "é undefined")
        #expect(!hasFailed && view.configuration.websiteDataStore.isPersistent == false)
        view.stopLoading()
    }

    private func answer(_ script: String, from page: WKWebView) async throws -> String {
        for _ in 0..<400 {
            if let answer = try? await page.evaluateJavaScript(script) as? String { return answer }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("The page never answered \(script)")
        return ""
    }
}
