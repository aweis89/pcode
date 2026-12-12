import Foundation
import Testing
import WebKit
@testable import Ghostty

@MainActor
struct PCodeBrowserSnapshotTests {
    private func bridge(_ tab: PCodeBrowserTab, _ script: String) async throws -> String {
        let result = try await tab.webView.callAsyncJavaScript(
            "const api = window.__pcodeBrowser; " + script,
            contentWorld: PCodeInspectorBrowserStore.agentWorld
        )
        return try #require(result as? String)
    }

    @Test func scopesAndProbesPreserveIdentityAndDiffBaseline() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <button>Outside</button>
        <div role="dialog" aria-label="Settings"><label>Notify<input type="checkbox" checked></label>
        <button disabled aria-expanded="false">Apply</button></div>
        <button style="position:absolute;top:2000px">Below</button>
        """)
        let first = try await bridge(tab, "return api.snapshot().elements;")
        #expect(first.contains("@e3 [input:checkbox] \"Notify\" checked"))
        #expect(first.contains("@e4 [button] \"Apply\" disabled expanded=false"))
        let dialog = try await bridge(tab, "return JSON.stringify(api.snapshot({scope:'dialog'}));")
        #expect(dialog.contains("Settings") && !dialog.contains("Outside") && !dialog.contains("Below"))
        let viewport = try await bridge(tab, "return JSON.stringify(api.snapshot({scope:'viewport'}));")
        #expect(viewport.contains("Outside") && !viewport.contains("Below"))
        let found = try await bridge(tab, "return api.snapshot({ref:'e2',query:'APPLY'}).elements;")
        #expect(found.hasPrefix("@e4 ") && !found.contains("Notify"))
        let changes = try await bridge(tab, """
        document.querySelector('button').outerHTML = '<button>New</button>';
        document.querySelector('[disabled]').disabled = false;
        const ready = api.probe({text:'New', gone:'Outside', dialog:true, ref:'e4', state:'enabled'});
        if (!ready.matched || api.snapshot({ref:'e1'}).ok) return 'unexpected probe or stale ref';
        return api.snapshot({changes_only:true}).elements;
        """)
        #expect(changes.contains("@e1 [removed]") && changes.contains("@e6 [button] \"New\""))
        #expect(changes.contains("@e4 ") && !changes.contains("Notify"))
        let unchanged = try await bridge(tab, "const s = api.snapshot({changes_only:true}); return s.elements + s.text;")
        #expect(unchanged.isEmpty)
    }

    @Test func frameAndShadowControlsAreActionableWithoutExposingEditors() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <iframe srcdoc="<button onclick='this.textContent=123'>Frame</button><input type=password value=private123>"></iframe>
        <iframe sandbox srcdoc="<button>Opaque</button>"></iframe>
        <div id="host"></div><script>
        document.querySelector('#host').attachShadow({mode:'open'}).innerHTML =
          '<button onclick="this.textContent=456">Shadow</button><div contenteditable=true aria-label=OTP>private456</div>';
        </script>
        """)
        let snapshot = try await bridge(tab, "return JSON.stringify([api.snapshot(), api.probe()]);")
        #expect(snapshot.contains("Frame") && snapshot.contains("Shadow"))
        #expect(snapshot.contains("[REDACTED]") && !snapshot.contains("private") && !snapshot.contains("Opaque"))
        let clicked = try await bridge(tab, """
        api.click('@e1'); api.click('@e3');
        return api.snapshot().text;
        """)
        #expect(clicked.contains("123") && clicked.contains("456") && !clicked.contains("private"))
        let moved = try await bridge(tab, """
        const field = document.querySelector('iframe').contentDocument.querySelector('input');
        field.type = 'text';
        document.body.append(field);
        return JSON.stringify([api.snapshot(), api.probe()]);
        """)
        #expect(moved.contains("input:text") && !moved.contains("private"))
    }

    @Test func paginationAndFindReachControlsPastBothLimits() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        let controls = String(repeating: "<button>Another</button>", count: 120)
        let text = String(repeating: "x", count: 4100)
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<p>\(text)</p>\(controls)<button>Last</button>")
        let first = try await bridge(tab, "const s = api.snapshot(); return s.elements + s.text;")
        #expect(first.contains("offset=120") && first.contains("narrow") && !first.contains("Last"))
        let next = try await bridge(tab, "return api.snapshot({offset:120}).elements;")
        let found = try await bridge(tab, "return api.snapshot({query:'last'}).elements;")
        #expect(next == found && found == "@e121 [button] \"Last\"")
    }
}
