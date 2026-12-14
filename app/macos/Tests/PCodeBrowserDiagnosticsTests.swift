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

    @Test
    func abortedRequestsAreNonErrorsAndRealFailuresKeepFailedHint() {
        var log = PCodeBrowserDiagnostics()
        let abortedFetch = log.receive([
            "kind": "fetch", "method": "POST", "ms": 3, "status": 0, "aborted": true, "route": "v1/*",
        ])
        let abortedXHR = log.receive([
            "kind": "xhr", "method": "GET", "ms": 1, "status": 0, "aborted": true, "route": "*",
        ])
        let failedFetch = log.receive([
            "kind": "fetch", "method": "POST", "ms": 12, "status": 0, "aborted": false, "route": "api/*",
        ])
        #expect(abortedFetch == nil)
        #expect(abortedXHR == nil)
        #expect(failedFetch == "fetch POST 0 12ms /api/*")

        let failedOnly = log.read("network", params: ["failed_only": true, "preview": true])["message"] as? String ?? ""
        #expect(failedOnly.contains("fetch POST 0 12ms /api/*"))
        #expect(failedOnly.contains("request failed"))
        #expect(!failedOnly.contains("aborted"))

        let all = log.read("network", params: [:])["message"] as? String ?? ""
        #expect(all.contains("fetch POST aborted 3ms /v1/*"))
        #expect(all.contains("xhr GET aborted 1ms /*"))
    }

    @Test
    func consoleDisplaySummaryScrubsURLAndRejectsUnsafeSchemes() {
        let scrubbed = PCodeBrowserDiagnostics.consoleDisplaySummary(for: [
            "kind": "fetch", "method": "GET", "status": 401, "ms": 42, "redirected": true,
            "url": "https://user:pass@api.example.com:8443/v1/session?token=secret#frag",
        ])
        #expect(scrubbed == "fetch GET 401 42ms https://api.example.com:8443/v1/session (redirected)")

        let userOnly = PCodeBrowserDiagnostics.consoleDisplaySummary(for: [
            "kind": "xhr", "method": "POST", "status": 500, "ms": 9,
            "url": "https://user@api.example.com/submit?k=1",
        ])
        #expect(userOnly == "xhr POST 500 9ms https://api.example.com/submit")

        // Non-failure responses (200, opaque, aborted) never produce a display summary.
        #expect(PCodeBrowserDiagnostics.consoleDisplaySummary(for: [
            "kind": "fetch", "method": "GET", "status": 200, "ms": 5, "url": "https://example.com/ok",
        ]) == nil)
        #expect(PCodeBrowserDiagnostics.consoleDisplaySummary(for: [
            "kind": "fetch", "method": "GET", "status": 0, "opaque": true, "ms": 5, "url": "https://example.com/ok",
        ]) == nil)
        #expect(PCodeBrowserDiagnostics.consoleDisplaySummary(for: [
            "kind": "fetch", "method": "POST", "status": 0, "aborted": true, "ms": 5, "url": "https://example.com/ok",
        ]) == nil)

        let oversized = "https://example.com/" + String(repeating: "a", count: 2_050)
        for bad in [
            "data:text/plain,secret", "javascript:alert(1)", "file:///etc/hosts", "not a url", "",
            "http:///no-host", "http:no-slashes/path", "https://example.com/a\nb", oversized,
        ] {
            let result = PCodeBrowserDiagnostics.consoleDisplaySummary(for: [
                "kind": "fetch", "method": "GET", "status": 500, "ms": 5, "url": bad,
            ])
            #expect(result == nil, "unexpected display summary for \(bad)")
        }
    }

    @Test
    func fixInProjectBriefUsesAgentMessageNotDisplayMessage() {
        let entry = PCodeBrowserConsoleEntry(
            timestamp: Date(),
            level: "network",
            message: "fetch GET 401 10ms /*",
            displayMessage: "fetch GET 401 10ms http://localhost:3000/private-endpoint"
        )
        let problems = PCodeBrowserFixBrief.recentProblems([entry])
        #expect(problems.requests == ["fetch GET 401 10ms /*"])
        #expect(!problems.requests.joined().contains("private-endpoint"))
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

    @Test @MainActor
    func abortedRequestsStayOutOfConsoleAndNavigationClearsEntries() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/": "<title>First</title>",
            "/next": "<title>Next</title><script>console.log('second-page-log');</script>",
        ])
        server.setPage("/private-endpoint", "unauthorized", status: "401 Unauthorized")
        defer { server.stop() }

        let store = Self.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let firstURL = URL(string: "http://localhost:\(server.port)/")!
        tab.webView.load(URLRequest(url: firstURL))
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url != firstURL {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        // Aborted fetch (pre-aborted and custom reason), aborted XHR, and reused XHR
        // inside onload should not produce console network errors.
        _ = try await tab.webView.callAsyncJavaScript("""
            const c1 = new AbortController();
            c1.abort();
            try { await fetch('/private-endpoint?token=abc', { method: 'POST', signal: c1.signal }); } catch (_) {}
            const c2 = new AbortController();
            c2.abort('cancelled-by-app');
            try { await fetch(new Request('/private-endpoint?token=req', { method: 'PUT', signal: c2.signal })); } catch (_) {}
            await new Promise(resolve => {
                const xhr = new XMLHttpRequest();
                xhr.open('GET', '/private-endpoint?token=def');
                xhr.addEventListener('loadend', resolve, { once: true });
                xhr.send();
                xhr.abort();
            });
            await new Promise(resolve => {
                const reused = new XMLHttpRequest();
                let step = 0;
                reused.onload = () => {
                    if (step === 0) {
                        step = 1;
                        reused.open('GET', '/');
                        reused.send();
                    } else {
                        resolve();
                    }
                };
                reused.open('GET', '/');
                reused.send();
            });
            await fetch('/private-endpoint?token=leak#frag');
            """, contentWorld: .page)

        var timeline = ""
        for _ in 0..<100 {
            timeline = tab.diagnostics("timeline", params: [:])["message"] as? String ?? ""
            if tab.consoleEntries.contains(where: { $0.level == "network" })
                && timeline.contains("fetch POST aborted")
                && timeline.contains("fetch PUT aborted")
                && timeline.contains("xhr GET aborted") {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        #expect(timeline.contains("fetch POST aborted"))
        #expect(timeline.contains("fetch PUT aborted"))
        #expect(timeline.contains("xhr GET aborted"))
        #expect(!timeline.contains("xhr GET 0"))
        #expect(!timeline.contains("private-endpoint"))
        #expect(!timeline.contains("leak"))

        let networkRPC = await store.performRPCAction("network", params: ["failed_only": true])
        let networkMsg = networkRPC["message"] as? String ?? ""
        #expect(networkMsg.contains("fetch GET 401"))
        #expect(!networkMsg.contains("aborted"))
        #expect(!networkMsg.contains("xhr GET 0"))
        #expect(!networkMsg.contains("private-endpoint"))

        // Only the real 401 fetch enters consoleEntries; UI shows scrubbed URL while agent gets route shape.
        let networkEntries = tab.consoleEntries.filter { $0.level == "network" }
        #expect(networkEntries.count == 1)
        let entry = try #require(networkEntries.first)
        #expect(entry.message.contains("fetch GET 401"))
        #expect(entry.message.contains("/*"))
        #expect(!entry.message.contains("private-endpoint"))
        #expect(entry.uiMessage.contains("http://localhost:\(server.port)/private-endpoint"))
        #expect(!entry.uiMessage.contains("leak"))
        #expect(!entry.uiMessage.contains("frag"))

        let rpcLogs = await store.performRPCAction("console_logs", params: [:])
        let rpcEntries = (rpcLogs["entries"] as? [[String: Any]]) ?? []
        let rpcJoined = rpcEntries.compactMap { $0["message"] as? String }.joined(separator: "\n")
        #expect(rpcJoined.contains("fetch GET 401"))
        #expect(!rpcJoined.contains("private-endpoint"))

        // Navigating to a new page clears old console entries and captures the new page's logs.
        let nextURL = URL(string: "http://localhost:\(server.port)/next")!
        tab.webView.load(URLRequest(url: nextURL))
        for _ in 0..<100 where tab.webView.isLoading || !tab.consoleEntries.contains(where: { $0.message == "second-page-log" }) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(tab.consoleEntries.contains(where: { $0.message == "second-page-log" }))
        #expect(!tab.consoleEntries.contains(where: { $0.level == "network" }))
    }
}
