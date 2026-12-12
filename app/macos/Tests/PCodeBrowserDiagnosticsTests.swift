import Foundation
import Testing
import WebKit
@testable import Ghostty

struct PCodeBrowserDiagnosticsTests {
    @Test
    func onlyKnownMetadataSurvivesAndClearingIsIndependent() {
        var log = PCodeBrowserDiagnostics()
        log.action("click")
        log.action("secret")
        log.console("secret")
        log.console("error")
        _ = log.receive(["kind": "validation", "reason": "secret"])
        _ = log.receive(["kind": "validation", "reason": "valueMissing", "value": "secret"])
        _ = log.receive(["kind": "fetch", "method": "secret", "ms": 12, "status": 404])
        let success = log.receive(["kind": "xhr", "method": "GET", "ms": 0, "status": 200])
        let failure = log.receive(["kind": "fetch", "method": "POST", "ms": 0, "status": 422,
                                   "url": "secret", "message": "secret", "body": "secret"])
        let opaque = log.receive(["kind": "fetch", "method": "GET", "ms": 0, "status": 0, "opaque": true])
        #expect(opaque == nil)
        #expect(success == nil)
        #expect(failure == "fetch POST 422 0ms")
        let filtered = log.read("network", params: ["failed_only": true, "clear": true])["message"] as? String ?? ""
        #expect(filtered.contains("fetch POST 422 0ms (after #1 click)"))
        #expect(!filtered.contains("opaque"))
        #expect(!filtered.contains("xhr"))
        #expect(!filtered.contains("validation"))
        let empty = log.read("network", params: [:])["message"] as? String ?? ""
        #expect(empty.contains("0 events"))
        let timeline = log.read("timeline", params: ["preview": true, "clear": true])["message"] as? String ?? ""
        #expect(timeline.contains("check request validation"))
        #expect(timeline.contains("valueMissing"))
        #expect(timeline.contains("fetch GET opaque"))
        #expect(timeline.contains("xhr GET 200"))
        #expect(timeline.contains("console error"))
        #expect(!timeline.contains("secret"))
    }

    @Test
    func routeShapeCannotSmuggleArbitrarySegments() {
        var log = PCodeBrowserDiagnostics()
        log.redirect()
        for route in ["api/users/*", "api/secret?token=xyz"] {
            _ = log.receive(["kind": "fetch", "method": "GET", "ms": 8, "status": 200,
                             "route": route, "redirected": true])
        }
        let text = log.read("timeline", params: [:])["message"] as? String ?? ""
        #expect(text.contains("navigation redirected"))
        #expect(text.contains("/api/users/* (redirected)"))
        #expect(!text.contains("secret"))
    }

    @Test
    func bothBuffersEvictOldestEvents() {
        var log = PCodeBrowserDiagnostics()
        for i in 0...100 {
            _ = log.receive(["kind": "xhr", "method": "GET", "ms": i, "status": 200])
        }
        for action in ["network", "timeline"] {
            let result = log.read(action, params: [:])["message"] as? String ?? ""
            #expect(result.contains("100 events"))
            #expect(!result.contains("#1 "))
            #expect(result.contains("#101 "))
        }
    }
}

extension PCodeBrowserTabTests {
    @Test @MainActor
    func captureValidationAndFetchWithoutContent() async throws {
        let store = Self.makeStore()
        let tab = store.activeTab
        tab.webView.loadHTMLString("<input required name='secret'>", baseURL: nil)
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !tab.webView.isLoading { break }
        }
        let value = try await tab.webView.callAsyncJavaScript("""
            document.querySelector('input').checkValidity();
            const response = await fetch('data:text/plain,secret');
            return await response.text();
            """, contentWorld: .page) as? String
        #expect(value == "secret")
        var output = ""
        for _ in 0..<100 {
            output = tab.diagnostics("timeline", params: ["preview": true])["message"] as? String ?? ""
            if output.contains("fetch GET 200") && output.contains("valueMissing") { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(output.contains("fetch GET 200"))
        #expect(output.contains("valueMissing"))
        #expect(!output.contains("secret"))
    }
}
