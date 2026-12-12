import Foundation
import Testing
import WebKit
@testable import Ghostty

struct PCodeBrowserOutcomeTests {
    @Test
    func importsOnlyExplicitClientSecret() {
        let json = #"{"installed":{"client_secret":"fixture","client_id":"other"}}"#
        #expect(PCodeOAuthDownload.clientSecret(Data(json.utf8)) == "fixture")
        #expect(PCodeOAuthDownload.clientSecret(Data(#"{"token":"fixture"}"#.utf8)) == nil)
        #expect(PCodeOAuthDownload.clientSecret(Data(repeating: 32, count: 65537)) == nil)
    }

    @Test @MainActor
    func workflowBindsTheDestinationWithoutReturningIt() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<a href='/first'>Next</a>")
        let first = await store.performRPCAction("snapshot", params: ["workflow": true])
        #expect(first["destinations"] == nil)
        let ids = try #require(first["target_ids"] as? [String: String])
        #expect(ids.count == 1)
        _ = await tab.evalBridge("document.querySelector('a').href = '/second'", arguments: [:])
        let second = await store.performRPCAction("snapshot", params: ["workflow": true])
        #expect(ids != second["target_ids"] as? [String: String])
    }

    @Test @MainActor
    func delayedDialogFormAndTimeout() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.webView.loadHTMLString("""
        <button onclick="setTimeout(()=>document.querySelector('dialog').showModal(),450)">Create client</button>
        <dialog>
          <select aria-label="Kind"><option>Web</option><option value="desktop-id">Desktop</option></select>
          <input aria-label="App name" required>
          <button onclick="document.querySelector('output').textContent=document.querySelector('input').value?'Created':'Missing name'">Save</button>
          <output role="alert"></output>
        </dialog>
        """, baseURL: URL(string: "https://example.com/"))
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(50))
            if !tab.webView.isLoading, tab.webView.url != nil { break }
        }
        func run(_ action: String, _ params: [String: Any] = [:]) async -> [String: Any] {
            await store.performRPCAction(action, params: params)
        }
        func ref(_ result: [String: Any], _ label: String) throws -> String {
            let rows = try #require(result["elements"] as? String)
            let row = try #require(rows.split(separator: "\n").first { $0.contains(label) })
            return String(row.prefix { $0 != " " })
        }
        let open = try ref(await run("snapshot"), "Create client")
        let invalid = await run("click", ["ref": open, "wait_for": ["typo": "bad"]])
        #expect(invalid["ok"] as? Bool == false)
        let outcome = await run("click", ["ref": open, "wait_for": ["dialog": true], "return_snapshot": true])
        #expect((outcome["message"] as? String)?.contains("Save") == true)
        let dialog = await run("snapshot", ["scope": "dialog"])
        let save = try ref(dialog, "[button] \"Save\"")
        let error = await run("click", ["ref": save])
        #expect((error["message"] as? String)?.contains("Missing name") == true)
        let selection = await run("select", ["ref": try ref(dialog, "Kind"), "value": "Desktop"])
        #expect(selection["ok"] as? Bool == true)
        let filled = await run("fill_form", ["fields": [["ref": try ref(dialog, "App name"), "value": "Demo"]]])
        #expect(filled["ok"] as? Bool == true)
        let created = await run("click", ["ref": save, "wait_for": ["text": "Created"]])
        #expect(created["ok"] as? Bool == true)
        let timeout = await run("wait_for", ["text": "never appears", "timeout_ms": 25])
        #expect((timeout["error"] as? String)?.contains("timed out") == true)
    }
}
