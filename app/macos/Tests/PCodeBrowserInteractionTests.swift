import AppKit
import Testing
import WebKit
@testable import Ghostty

@MainActor
struct PCodeBrowserInteractionTests {
    private func fixture(_ html: String) async throws -> PCodeInspectorBrowserStore {
        let store = PCodeBrowserTabTests.makeStore()
        let view = store.activeTab.webView
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.loadHTMLString(html, baseURL: URL(string: "https://example.com/")!)
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !view.isLoading, view.url != nil { break }
        }
        let snapshot = await store.activeTab.evalBridge("window.__pcodeBrowser.snapshot()", arguments: [:])
        try #require(snapshot["ok"] as? Bool == true)
        return store
    }

    private func run(_ store: PCodeInspectorBrowserStore, _ action: String, _ params: [String: Any]) async -> Bool {
        let result = await store.activeTab.evalBridge(
            "window.__pcodeBrowser.interact(action, params)", arguments: ["action": action, "params": params]
        )
        return result["ok"] as? Bool == true
    }

    private func matches(_ store: PCodeInspectorBrowserStore, _ expression: String) async -> Bool {
        let result = await store.activeTab.evalBridge(expression, arguments: [:])
        return result["value"] as? Bool == true
    }

    @Test func formPreflightAndIdempotentCheck() async throws {
        let store = try await fixture("""
        <input><select><option value="a">A</option><option value="b">B</option></select>
        <input type="checkbox" onchange="this.dataset.changed = 'yes'"><input type="password">
        """)
        let first = ["ref": "@e1", "value": "example"]
        #expect(await !run(store, "fill_form", ["fields": [first, ["ref": "@e4", "value": "forbidden"]]]))
        #expect(await matches(store, "document.querySelector('input').value === ''"))
        #expect(await !run(store, "press", ["ref": "e4", "key": "Enter"]))
        #expect(await !run(store, "select", ["ref": "e2", "value": "missing"]))
        #expect(await run(store, "fill_form", ["fields": [first, ["ref": "@e2", "value": "b"]]]))
        #expect(await matches(store, "document.querySelector('input').value === 'example' && document.querySelector('select').value === 'b'"))
        for _ in 0..<2 {
            #expect(await run(store, "check", ["ref": "@e3", "checked": true]))
        }
        #expect(await matches(store, "document.querySelector('input:checked')?.dataset.changed === 'yes'"))
    }

    @Test func syntheticEventsAndScrolling() async throws {
        let store = try await fixture("""
        <button draggable="true" onmouseenter="this.dataset.hover = 1" onkeydown="this.dataset.key = event.key"
                onpointerdown="this.dataset.down = 1" onclick="this.dataset.clicked = this.dataset.down">Source</button>
        <button style="display:block;margin-top:1500px" ondragover="event.preventDefault()"
                ondrop="this.dataset.drop = 1">Target</button>
        """)
        #expect(await run(store, "hover", ["ref": "e1"]))
        #expect(await run(store, "press", ["ref": "e1", "key": "Escape"]))
        #expect(await matches(store, "window.__pcodeBrowser.click('e1').ok"))
        #expect(await matches(store, "document.querySelector('button[data-hover][data-key=Escape][data-clicked]') !== null"))
        #expect(await run(store, "scroll_to", ["ref": "e2"]))
        #expect(await matches(store, "window.scrollY > 0"))
        #expect(await run(store, "drag", ["ref": "e1", "target": "e2"]))
        #expect(await matches(store, "document.querySelector('button[data-drop]') !== null"))
    }

    @Test func enterRespectsDisabledDefaultSubmitter() async throws {
        let store = try await fixture("""
        <form onsubmit="event.preventDefault(); this.dataset.sent = 1">
        <input><button disabled>Submit</button></form>
        """)
        #expect(await run(store, "press", ["ref": "e1", "key": "Enter"]))
        #expect(await matches(store, "!document.querySelector('form').dataset.sent"))
    }

    @Test func removingAnOverlayInvalidatesEvenAnUnmovedHit() async throws {
        let store = try await fixture("""
        <style>button {position:absolute;inset:0;width:100px;height:50px}</style>
        <button>Behind</button><button id="front">Front</button>
        """)
        #expect(await matches(store, "window.__pcodeBrowser.setSensitiveMask(true).ok && window.__pcodeBrowser.setSensitiveMask(false).ok"))
        #expect(await matches(store, "(document.querySelector('#front').remove(), true)"))
        #expect(await !run(store, "click_at", ["x": 20, "y": 20]))
    }

    @Test func coordinateClickNeedsCurrentScreenshotAndRejectsPasswordLabels() async throws {
        let store = try await fixture("""
        <button style="position:absolute;left:0;top:0;width:100px;height:40px" onclick="this.dataset.x = event.clientX">OK</button>
        <label style="position:absolute;left:0;top:60px" for="secret">Password</label>
        <input id="secret" type="password" style="position:absolute;top:120px">
        """)
        let point = ["x": 20, "y": 15]
        let capture = "window.__pcodeBrowser.setSensitiveMask(true).ok && window.__pcodeBrowser.setSensitiveMask(false).ok"
        #expect(await !run(store, "click_at", point))
        #expect(await run(store, "annotate", ["enabled": true]))
        #expect(await matches(store, "document.documentElement.lastElementChild.getAttribute('aria-hidden') === 'true'"))
        #expect(await matches(store, capture))
        #expect(await run(store, "annotate", ["enabled": false]))
        #expect(await matches(store, "document.documentElement.lastElementChild === document.body"))
        #expect(await !run(store, "click_at", ["x": 10, "y": 65]))
        #expect(await !run(store, "click_at", ["x": 10, "y": 125]))
        #expect(await matches(store, "(document.querySelector('button').style.left = '5px', true)"))
        #expect(await !run(store, "click_at", point))
        #expect(await matches(store, capture))
        #expect(await run(store, "click_at", point))
        #expect(await matches(store, "document.querySelector('button').dataset.x === '20'"))
    }
}
