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

    fileprivate static func richRequest(_ full: String, status: Int = 500, contentType: String = "application/json",
                                    body: String = #"{"error":"boom","access_token":"tok-123"}"#) -> [String: Any] {
        [
            "kind": "fetch", "method": "POST", "ms": 12, "status": status, "route": "api/*/*",
            "full": full, "contentType": contentType, "body": body,
            "reqHeaders": [["Content-Type", "application/json"], ["Authorization", "Bearer abc.def"]],
            "resHeaders": [["content-type", contentType], ["x-request-id", "req-7"]],
        ]
    }

    @Test
    func loopbackRequestsFromLocalDevPageGetFullDetail() {
        var log = PCodeBrowserDiagnostics()
        let full = "http://localhost:3000/api/items/42?id=3&token=abc&apiKey=zz&author=me#frag"
        let failure = log.receive(Self.richRequest(full), localDev: true)
        // The console / Fix-in-project summary keeps the strict route shape.
        #expect(failure == "fetch POST 500 12ms /api/*/*")

        let network = log.read("network", params: [:])["message"] as? String ?? ""
        #expect(network.contains("fetch POST 500 12ms /api/items/42?id=3&token=[redacted]&apiKey=[redacted]&author=me"))
        #expect(!network.contains("abc&") && !network.contains("zz") && !network.contains("frag"))
        #expect(network.contains("    content-type: application/json"))
        #expect(network.contains("    authorization: [redacted]"))
        #expect(network.contains("    x-request-id: req-7"))
        #expect(network.contains("  response body (application/json):\n    {\"error\":\"boom\""))
        #expect(!network.contains("tok-123"))
        #expect(network.contains("1 events"))

        // Timeline gets the path but not the headers or body.
        let timeline = log.read("timeline", params: [:])["message"] as? String ?? ""
        #expect(timeline.contains("/api/items/42?id=3"))
        #expect(!timeline.contains("x-request-id") && !timeline.contains("boom"))

        for loopback in ["http://127.0.0.1:8000/x", "http://[::1]:8000/x", "http://app.localhost/x"] {
            var other = PCodeBrowserDiagnostics()
            _ = other.receive(Self.richRequest(loopback), localDev: true)
            #expect((other.read("network", params: [:])["message"] as? String ?? "").contains("ms /x"), "\(loopback)")
        }
    }

    @Test
    func remotePagesAndRemoteTargetsKeepStrictDiagnostics() {
        let cases: [(String, Bool)] = [
            ("http://localhost:3000/api/items/42?token=abc", false), // page not local dev
            ("https://api.example.com/api/items/42?token=abc", true), // remote target from a local page
            ("http://10.0.0.5/api/items/42", true),
            ("javascript:alert(1)", true),
            ("http://localhost:3000/a b", true),
        ]
        for (full, localDev) in cases {
            var log = PCodeBrowserDiagnostics()
            let failure = log.receive(Self.richRequest(full), localDev: localDev)
            #expect(failure == "fetch POST 500 12ms /api/*/*")
            let network = log.read("network", params: [:])["message"] as? String ?? ""
            let lines = network.split(separator: "\n")
            #expect(lines.count == 2, "\(full)")
            #expect(lines.last?.hasSuffix(" fetch POST 500 12ms /api/*/*") == true, "\(full)")
            for leak in ["items", "token", "example", "boom", "request-id", "authorization", "Bearer"] {
                #expect(!network.contains(leak), "\(full) leaked \(leak)")
            }
        }
    }

    @Test
    func localDetailHeadersRedactSecrets() {
        var log = PCodeBrowserDiagnostics()
        var data = Self.richRequest("http://localhost:5173/api")
        data["reqHeaders"] = [
            ["Authorization", "Basic dXNlcjpwYXNz"], ["Cookie", "sid=1"], ["Proxy-Authorization", "x"],
            ["X-Api-Key", "k1"], ["X-CSRF-Token", "c1"], ["X-Session-Id", "s1"], ["X-Client-Secret", "s2"],
            ["Accept", "application/json"], ["X-Trace", "Bearer sk-abcdefghijklmnopqrstuvwxyz"],
            ["Bad Name", "dropped"], ["X-Newline", "a\r\nInjected: yes"],
        ]
        data["resHeaders"] = [["Set-Cookie", "sid=2"], ["WWW-Authenticate", "Digest realm=\"dev\""],
                              ["Content-Type", "application/json"]]
        _ = log.receive(data, localDev: true)
        let network = log.read("network", params: [:])["message"] as? String ?? ""
        for name in ["authorization", "cookie", "proxy-authorization", "x-api-key", "x-csrf-token",
                     "x-session-id", "x-client-secret", "set-cookie"] {
            #expect(network.contains("    \(name): [redacted]"), "\(name)")
        }
        for secret in ["dXNlcjpwYXNz", "sid=1", "sid=2", "k1", "c1", "s1", "s2", "sk-abcdefghijklmnop", "dropped"] {
            #expect(!network.contains(secret), "\(secret)")
        }
        #expect(network.contains("    accept: application/json"))
        #expect(network.contains("    www-authenticate: Digest realm=\"dev\""))
        #expect(network.contains("    x-newline: aInjected: yes"))
        #expect(!network.contains("\nInjected"))
    }

    @Test
    func localDetailBodiesAreCappedTextOnlyAndBudgeted() {
        typealias Local = PCodeBrowserDiagnostics.LocalDetails
        var log = PCodeBrowserDiagnostics()
        let long = String(repeating: "é", count: 3_000) // 6000 UTF-8 bytes
        _ = log.receive(Self.richRequest("http://localhost/a", contentType: "text/plain", body: long), localDev: true)
        var network = log.read("network", params: ["clear": true])["message"] as? String ?? ""
        #expect(network.contains("response body (text/plain, truncated):"))
        let bodyLine = network.split(separator: "\n").last.map(String.init) ?? ""
        #expect(bodyLine.utf8.count <= Local.maxBodyBytes + 4)
        #expect(bodyLine.hasSuffix("…"))

        // Binary, unknown-type successes, and binary-looking text never show a body.
        let skipped: [(Int, String, String)] = [
            (500, "image/png", "PNGDATA"), (200, "application/octet-stream", "BINDATA"),
            (200, "", "UNTYPED"), (200, "text/event-stream", "STREAMDATA"), (500, "text/plain", "NUL\u{0}DATA"),
        ]
        for (status, type, body) in skipped {
            _ = log.receive(Self.richRequest("http://localhost/b", status: status, contentType: type, body: body),
                            localDev: true)
        }
        // Successful JSON/text responses and failures with no type do show one.
        _ = log.receive(Self.richRequest("http://localhost/c", status: 200, contentType: "text/html", body: "<p>OK200</p>"),
                        localDev: true)
        var untypedFailure = Self.richRequest("http://localhost/d", status: 404, contentType: "", body: "NOT_FOUND")
        untypedFailure["contentType"] = nil
        _ = log.receive(untypedFailure, localDev: true)
        network = log.read("network", params: ["clear": true])["message"] as? String ?? ""
        for hidden in ["PNGDATA", "BINDATA", "UNTYPED", "STREAMDATA", "NUL"] {
            #expect(!network.contains(hidden), "\(hidden)")
        }
        #expect(network.contains("<p>OK200</p>"))
        #expect(network.contains("NOT_FOUND"))

        // Multi-line bodies are indented so they can't forge event lines.
        _ = log.receive(Self.richRequest("http://localhost/e", body: "line1\n#99 0 fetch GET 200 1ms /forged"),
                        localDev: true)
        network = log.read("network", params: ["clear": true])["message"] as? String ?? ""
        #expect(network.contains("\n    #99 0 fetch GET 200 1ms /forged"))
        #expect(!network.split(separator: "\n").contains(where: { $0.hasPrefix("#99") }))

        // The total details budget drops the oldest details first; summaries stay.
        let big = String(repeating: "x", count: 4_000)
        for i in 0..<40 {
            _ = log.receive(Self.richRequest("http://localhost/n\(i)", contentType: "text/plain", body: big + "\(i)"),
                            localDev: true)
        }
        network = log.read("network", params: [:])["message"] as? String ?? ""
        #expect(network.contains("40 events"))
        #expect(network.contains(" /n0"))
        let bodies = network.components(separatedBy: "response body").count - 1
        #expect(bodies > 0 && bodies < 40)
        #expect(network.utf8.count < PCodeBrowserDiagnostics.detailsBudget + 40 * 120)
        #expect(network.range(of: "/n39[^\\n]*\\n  request headers", options: .regularExpression) != nil)
        #expect(network.range(of: "/n0[^\\n]*\\n  request headers", options: .regularExpression) == nil)

        // A secret straddling the 2 KB cut is scrubbed before cutting, not half shown.
        let padding = String(repeating: "a", count: 2_030)
        let straddle = #"{"pad":""# + padding + #"","accessToken":"eyJSECRETSECRETSECRET"}"#
        _ = log.receive(Self.richRequest("http://localhost/s", body: straddle), localDev: true)
        // camelCase secret keys are redacted, a bare error `code` is kept, and an unterminated
        // secret value at the end of the excerpt is still redacted.
        _ = log.receive(Self.richRequest("http://localhost/k", body:
            #"{"code":"NOT_FOUND","sessionToken":"st-1","csrfToken":"ct-1","privateKey":"pk-1","jwt":"j.w.t","authCode":4242,"refreshToken":"#
            + #""rt-unterminated"#), localDev: true)
        // Unicode line breaks and bidi overrides can't start an unindented line or reorder text.
        _ = log.receive(Self.richRequest("http://localhost/u",
                                         body: "a\u{2028}#98 forged\u{0085}#97 forged\u{202E}x"), localDev: true)
        network = log.read("network", params: ["clear": true])["message"] as? String ?? ""
        for secret in ["eyJ", "SECRET", "st-1", "ct-1", "pk-1", "j.w.t", "4242", "rt-unterminated"] {
            #expect(!network.contains(secret), "\(secret)")
        }
        #expect(network.contains(#""code":"NOT_FOUND""#))
        #expect(network.contains("a#98 forged#97 forgedx"))
        for scalar in ["\u{2028}", "\u{0085}", "\u{202E}"] { #expect(!network.contains(scalar)) }
        #expect(Local.redactedJSONValues(#"{"refreshToken":"rt-unterminated"#) == #"{"refreshToken":"[redacted]""#)

        #expect(Local.truncated("abcdef", bytes: 5) == "ab…")
        #expect(Local.redactedQuery("q=1&session_id=2&authCode=3&page=4") == "q=1&session_id=[redacted]&authCode=[redacted]&page=4")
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

    @Test
    func networkEntriesComeFromRedactedLocalDevRecordsOnly() {
        var log = PCodeBrowserDiagnostics()
        let full = "http://localhost:3000/api/items/42?id=3&token=abc#frag"
        _ = log.receive(Self.richRequest(full), localDev: true)
        // Remote pages and non-local targets keep strict summaries and never reach the drawer.
        _ = log.receive(Self.richRequest("http://localhost:3000/api/x"), localDev: false)
        _ = log.receive(Self.richRequest("https://example.com/api/x"), localDev: true)
        var ok = Self.richRequest("http://127.0.0.1:8000/ok", status: 200, body: #"{"fine":true}"#)
        ok["method"] = "GET"
        ok["kind"] = "xhr"
        ok["redirected"] = true
        _ = log.receive(ok, localDev: true)
        _ = log.receive(["kind": "fetch", "method": "GET", "status": 0, "ms": 3, "full": "http://localhost/down"],
                        localDev: true)

        let entries = log.localRequests
        #expect(entries.map(\.path) == ["/api/items/42?id=3&token=[redacted]", "/ok", "/down"])
        #expect(entries.map(\.id) == entries.map(\.id).sorted())
        #expect(Set(entries.map(\.id)).count == 3)

        let failed = entries[0]
        #expect(failed.kind == "fetch" && failed.method == "POST" && failed.statusLabel == "500")
        #expect(failed.elapsedMs == 12 && failed.failed && failed.hint == "server error")
        #expect(failed.pathWithoutQuery == "/api/items/42")
        #expect(failed.queryItems == ["id=3", "token=[redacted]"])
        let detail = failed.detailText ?? ""
        #expect(detail.contains("request headers:\n  content-type: application/json"))
        #expect(detail.contains("  authorization: [redacted]"))
        #expect(detail.contains("response body (application/json):\n  {\"error\":\"boom\""))
        for secret in ["abc", "frag", "tok-123", "abc.def"] {
            #expect(!detail.contains(secret) && !failed.copyText.contains(secret), "\(secret)")
        }

        #expect(entries[1].kind == "xhr" && entries[1].statusLabel == "200" && entries[1].redirected)
        #expect(!entries[1].failed && entries[1].hint == nil && entries[1].queryItems.isEmpty)
        #expect(entries[2].statusLabel == "failed" && entries[2].hint == "request failed")
        #expect(entries[2].details == nil && entries[2].detailText == nil)
        #expect(entries[2].copyText == "GET failed 3ms fetch /down — request failed")

        log.clearNetwork()
        #expect(log.localRequests.isEmpty)
        #expect((log.read("network", params: [:])["message"] as? String ?? "").contains("0 events"))
    }

    @Test
    func networkEntriesFollowTheBufferLimitAndDetailsBudget() {
        var log = PCodeBrowserDiagnostics()
        let body = "{\"error\":\"" + String(repeating: "x", count: 1_900) + "\"}"
        for index in 0..<120 {
            _ = log.receive(Self.richRequest("http://localhost:3000/r\(index)", body: body), localDev: true)
        }
        let entries = log.localRequests
        #expect(entries.count == 100)
        #expect(entries.first?.path == "/r20" && entries.last?.path == "/r119")
        let kept = entries.reduce(0) { $0 + ($1.details?.utf8.count ?? 0) }
        #expect(kept <= PCodeBrowserDiagnostics.detailsBudget)
        #expect(entries.first?.details == nil && entries.last?.details != nil)

        // Clearing through the agent's `network` read empties the drawer too.
        _ = log.read("network", params: ["clear": true])
        #expect(log.localRequests.isEmpty)
    }

    @Test
    func networkRevisionMovesOnlyWithTheRequestLog() {
        var log = PCodeBrowserDiagnostics()
        var revision = log.networkRevision
        log.console("error")
        log.action("click")
        log.navigation(byAgent: false)
        _ = log.read("network", params: [:])
        _ = log.read("timeline", params: ["clear": true])
        #expect(log.networkRevision == revision)

        _ = log.receive(Self.richRequest("http://localhost:3000/a"), localDev: true)
        #expect(log.networkRevision != revision)
        revision = log.networkRevision
        log.clearNetwork()
        #expect(log.networkRevision != revision)
    }
}

extension PCodeBrowserTabTests {
    @Test @MainActor
    func localDevTrustNeedsLoopbackOriginAndPage() {
        let local = URL(string: "http://localhost:3000/")
        #expect(PCodeBrowserTab.isLocalDevOrigin(protocol: "http", host: "localhost", pageURL: local))
        #expect(PCodeBrowserTab.isLocalDevOrigin(protocol: "http", host: "127.0.0.1", pageURL: local))
        #expect(PCodeBrowserTab.isLocalDevOrigin(protocol: "https", host: "::1", pageURL: URL(string: "https://[::1]:8443/")))
        #expect(PCodeBrowserTab.isLocalDevOrigin(protocol: "http", host: "app.localhost", pageURL: local))
        // A remote origin, a remote page, an opaque (empty) origin, odd schemes and smuggled hosts.
        #expect(!PCodeBrowserTab.isLocalDevOrigin(protocol: "https", host: "example.com", pageURL: local))
        #expect(!PCodeBrowserTab.isLocalDevOrigin(protocol: "http", host: "localhost",
                                                  pageURL: URL(string: "https://example.com/")))
        #expect(!PCodeBrowserTab.isLocalDevOrigin(protocol: "http", host: "localhost", pageURL: nil))
        #expect(!PCodeBrowserTab.isLocalDevOrigin(protocol: "", host: "", pageURL: local))
        #expect(!PCodeBrowserTab.isLocalDevOrigin(protocol: "file", host: "localhost", pageURL: local))
        #expect(!PCodeBrowserTab.isLocalDevOrigin(protocol: "http", host: "evil.com/@localhost", pageURL: local))
        #expect(!PCodeBrowserTab.isLocalDevOrigin(protocol: "http", host: "localhost.evil.com", pageURL: local))
    }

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
        // A localhost page gets the real path for loopback requests, with secret query values redacted.
        #expect(timeline.contains("/private-endpoint?token=[redacted]"))
        #expect(!timeline.contains("leak"))
        #expect(!timeline.contains("frag"))

        let networkRPC = await store.performRPCAction("network", params: ["failed_only": true])
        let networkMsg = networkRPC["message"] as? String ?? ""
        #expect(networkMsg.contains("fetch GET 401"))
        #expect(!networkMsg.contains("aborted"))
        #expect(!networkMsg.contains("xhr GET 0"))
        #expect(networkMsg.contains("/private-endpoint?token=[redacted]"))
        #expect(!networkMsg.contains("leak"))

        // Only the real 401 fetch enters consoleEntries; UI shows scrubbed URL while agent gets route shape.
        let networkEntries = tab.consoleEntries.filter { $0.level == "network" }
        #expect(networkEntries.count == 1)
        let entry = try #require(networkEntries.first)
        // Console entries (and the Fix-in-project brief) keep the strict route shape.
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

    @Test @MainActor
    func localDevPageReportsHeadersAndBodiesForLoopbackRequests() async throws {
        let server = try await LocalHTTPServer(pages: ["/": "<title>Dev</title>"])
        server.setPage("/api/fail", #"{"error":"db down","password":"hunter2"}"#,
                       headers: "X-Request-Id: r-42\r\nSet-Cookie: sid=topsecret", status: "500 Internal Server Error")
        server.setPage("/api/ok", "<p>all good</p>")
        defer { server.stop() }

        let store = Self.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let pageURL = URL(string: "http://127.0.0.1:\(server.port)/")!
        tab.webView.load(URLRequest(url: pageURL))
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url != pageURL {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let text = try await tab.webView.callAsyncJavaScript("""
            const failed = await fetch('/api/fail?q=1&api_key=k9', {
                method: 'POST', headers: {'Content-Type': 'application/json', 'Authorization': 'Bearer t0k'}, body: '{}'
            });
            const body = await failed.text();
            await new Promise(resolve => {
                const xhr = new XMLHttpRequest();
                xhr.open('GET', '/api/ok');
                xhr.setRequestHeader('X-Csrf-Token', 'csrf1');
                xhr.setRequestHeader('Accept', 'text/html');
                xhr.onloadend = resolve;
                xhr.send();
            });
            return body;
            """, contentWorld: .page) as? String
        // The page still reads the whole body after the hook's excerpt copy.
        #expect(text?.contains("db down") == true)

        var network = ""
        for _ in 0..<100 {
            network = await store.performRPCAction("network", params: [:])["message"] as? String ?? ""
            if network.contains("xhr GET 200") && network.contains("fetch POST 500") { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(network.contains("fetch POST 500"))
        #expect(network.contains("/api/fail?q=1&api_key=[redacted]"))
        #expect(network.contains("    authorization: [redacted]"))
        #expect(network.contains("    content-type: application/json"))
        #expect(network.contains("    x-request-id: r-42"))
        #expect(network.contains("    set-cookie: [redacted]") || !network.contains("set-cookie"))
        #expect(network.contains("db down"))
        #expect(network.contains("xhr GET 200"))
        #expect(network.contains("/api/ok"))
        #expect(network.contains("    x-csrf-token: [redacted]"))
        #expect(network.contains("    accept: text/html"))
        #expect(network.contains("<p>all good</p>"))
        for secret in ["k9", "t0k", "hunter2", "topsecret", "csrf1"] {
            #expect(!network.contains(secret), "\(secret)")
        }
    }

    @Test @MainActor
    func tabPublishesNetworkEntriesLive() {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        #expect(tab.networkEntries.isEmpty)
        _ = tab.activity.receive(PCodeBrowserDiagnosticsTests.richRequest("http://localhost:3000/api/a"), localDev: true)
        #expect(tab.networkEntries.map(\.path) == ["/api/a"])
        tab.activity.action("click")
        #expect(tab.networkEntries.count == 1)
        tab.activity.clearNetwork()
        #expect(tab.networkEntries.isEmpty)
        _ = tab.activity.receive(PCodeBrowserDiagnosticsTests.richRequest("http://localhost:3000/api/b"), localDev: true)
        #expect(tab.networkEntries.count == 1)
        tab.activity.clear()
        #expect(tab.networkEntries.isEmpty)
    }
}
