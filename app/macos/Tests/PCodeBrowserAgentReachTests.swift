import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

/// Native (trusted) input, cross-origin frames and closed shadow roots for the agent bridge.
@MainActor
struct PCodeBrowserAgentReachTests {
    /// Installs the tab's view in a borderless window (which never becomes key) next to a text
    /// view holding first responder, like the user's terminal beside the browser pane.
    private func host(_ tab: PCodeBrowserTab) -> (window: NSWindow, terminal: NSTextView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        tab.webView.frame = container.bounds
        container.addSubview(tab.webView)
        let terminal = NSTextView(frame: NSRect(x: 0, y: 0, width: 4, height: 4))
        container.addSubview(terminal)
        window.contentView = container
        PCodeTestDisplay.show(window)
        window.makeFirstResponder(terminal)
        return (window, terminal)
    }

    private func page(_ tab: PCodeBrowserTab, _ script: String, in frame: WKFrameInfo? = nil) async throws -> String {
        let raw = try await tab.webView.callAsyncJavaScript(script, arguments: [:], in: frame, contentWorld: .page)
        return (raw as? String) ?? "\(raw ?? "nil")"
    }

    private func ref(_ elements: String, labeled label: String) throws -> String {
        let line = try #require(elements.split(separator: "\n").first { $0.contains(label) })
        return String(try #require(line.split(separator: " ").first))
    }

    // MARK: - Native input

    @Test func nativeClickAndTypeAreTrustedWithoutTakingFocus() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        let (window, terminal) = host(tab)
        defer { window.close() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <html><body style="margin:0">
        <button id="b" style="margin:40px" onclick="this.dataset.trusted = String(event.isTrusted)">Go</button>
        <input id="i" aria-label="Name" value="old">
        <script>
          i.addEventListener('keydown', e => { i.dataset.key = String(e.isTrusted); });
          i.addEventListener('input', e => { i.dataset.input = String(e.isTrusted); });
        </script>
        </body></html>
        """)
        #expect(!window.isKeyWindow)
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let elements = snapshot["elements"] as? String ?? ""
        let button = try ref(elements, labeled: "\"Go\"")
        let field = try ref(elements, labeled: "\"Name\"")

        let clicked = await store.performRPCAction("click", params: ["ref": button])
        #expect(clicked["ok"] as? Bool == true)
        #expect(clicked["input"] as? String == "native", "\(clicked)")
        #expect((clicked["message"] as? String)?.contains("native input") == true)
        #expect(try await page(tab, "return document.getElementById('b').dataset.trusted") == "true")

        let typed = await store.performRPCAction("type", params: ["ref": field, "text": "Ada Lovelace!"])
        #expect(typed["input"] as? String == "native", "\(typed)")
        #expect(try await page(tab, "return document.getElementById('i').value") == "Ada Lovelace!")
        #expect(try await page(tab, "return document.getElementById('i').dataset.key") == "true")
        #expect(try await page(tab, "return document.getElementById('i').dataset.input") == "true")
        // The agent's own trusted keystrokes don't taint the field.
        let after = await store.performRPCAction("snapshot", params: [:])
        #expect((after["elements"] as? String)?.contains("value=\"Ada Lovelace!\"") == true, "\(after)")
        // Keyboard focus stays with the user's view.
        #expect(window.firstResponder === terminal)
    }

    @Test func backgroundTabUsesOffscreenStageForNativeInput() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.newTab(activate: false)
        // Never mounted in any window and starts with zero bounds, like "New Background Tab for Agent".
        #expect(tab.webView.window == nil)
        #expect(tab.webView.bounds == .zero)
        tab.webView.loadHTMLString("""
        <html><body style="margin:0">
        <button id="b" style="position:absolute;left:20px;top:20px;width:100px;height:36px"
                onclick="this.dataset.trusted = String(event.isTrusted)">Go</button>
        <input id="i" aria-label="Name" style="position:absolute;left:20px;top:80px;width:200px;height:30px">
        <script>
          i.addEventListener('input', e => { i.dataset.input = String(e.isTrusted); });
        </script>
        </body></html>
        """, baseURL: URL(string: "https://bg.example/")!)
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !tab.webView.isLoading,
               (try? await page(tab, "return document.readyState")) == "complete" { break }
        }
        // Screenshot FIRST on a zero-bounds background tab exercises `resizedFromEmpty` staging
        // before any click/type has sized the view, followed by click_at, click, and type.
        let shot = await tab.performAgentAction("screenshot", params: [:])
        #expect(shot["ok"] as? Bool == true, "\(shot)")
        #expect(tab.webView.window == nil)

        let clickedAt = await tab.performAgentAction("click_at", params: ["x": 60, "y": 38])
        #expect(clickedAt["ok"] as? Bool == true, "\(clickedAt)")
        #expect(clickedAt["input"] as? String == "native", "\(clickedAt)")
        #expect(try await page(tab, "return document.getElementById('b').dataset.trusted") == "true")
        #expect(tab.webView.window == nil)

        // Snapshot, click, and type all run natively via the offscreen stage.
        _ = try await page(tab, "document.getElementById('b').dataset.trusted = 'reset'")
        let snapshot = await tab.performAgentAction("snapshot", params: [:])
        let elements = snapshot["elements"] as? String ?? ""
        let button = try ref(elements, labeled: "\"Go\"")
        let field = try ref(elements, labeled: "\"Name\"")

        let clicked = await tab.performAgentAction("click", params: ["ref": button])
        #expect(clicked["ok"] as? Bool == true, "\(clicked)")
        #expect(clicked["input"] as? String == "native", "\(clicked)")
        #expect(try await page(tab, "return document.getElementById('b').dataset.trusted") == "true")
        #expect(tab.webView.window == nil)
        #expect(!PCodeBrowserNativeInput.Stage.isStaged(tab.webView))

        let typed = await tab.performAgentAction("type", params: ["ref": field, "text": "Hello bg!"])
        #expect(typed["ok"] as? Bool == true, "\(typed)")
        #expect(typed["input"] as? String == "native", "\(typed)")
        #expect(try await page(tab, "return document.getElementById('i').value") == "Hello bg!")
        #expect(try await page(tab, "return document.getElementById('i').dataset.input") == "true")
        #expect(tab.webView.window == nil)
    }

    @Test func stageLeasesRefcountRestoreAndRespectUITakeover() {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let original = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.translatesAutoresizingMaskIntoConstraints = false
        original.addSubview(view)
        #expect(view.window == nil)

        // Nested leases share one stage window until the last lease releases.
        let lease1 = PCodeBrowserNativeInput.Stage.lease(view)
        let lease2 = PCodeBrowserNativeInput.Stage.lease(view)
        #expect(lease1 != nil && lease2 != nil)
        #expect(PCodeBrowserNativeInput.Stage.isStaged(view))
        #expect(view.window != nil && lease1?.owns(view.window!) == true)
        lease1?.release()
        #expect(PCodeBrowserNativeInput.Stage.isStaged(view))
        lease2?.release()
        #expect(!PCodeBrowserNativeInput.Stage.isStaged(view))
        #expect(view.superview === original)

        // If another tab takes over the previous superview while staged, release won't pile on top.
        let lease3 = PCodeBrowserNativeInput.Stage.lease(view)
        let otherTabView = NSView(frame: original.bounds)
        original.addSubview(otherTabView)
        lease3?.release()
        #expect(view.superview == nil)
        #expect(original.subviews == [otherTabView])

        // If the UI attaches the staged view to a real container mid-action, release leaves it there.
        let lease4 = PCodeBrowserNativeInput.Stage.lease(view)
        let uiContainer = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.removeFromSuperview()
        uiContainer.addSubview(view)
        #expect(!PCodeBrowserNativeInput.Stage.isStaged(view))
        // A concurrent lease after the view was taken out and detached again gets a fresh stage.
        let lease5 = PCodeBrowserNativeInput.Stage.lease(view)
        #expect(lease5 != nil)
        #expect(PCodeBrowserNativeInput.Stage.isStaged(view))
        lease4?.release()
        #expect(PCodeBrowserNativeInput.Stage.isStaged(view))
        lease5?.release()
        #expect(!PCodeBrowserNativeInput.Stage.isStaged(view))
        #expect(view.superview === uiContainer)
    }

    @Test func sameOriginIframeClickAtAndPressDoNotDoubleFire() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        let (window, _) = host(tab)
        defer { window.close() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <html><body style="margin:0">
        <iframe id="f" style="position:absolute;left:0;top:0;width:300px;height:200px;border:0"
          srcdoc='<body style="margin:0"><button id="ib" style="position:absolute;left:10px;top:10px;width:100px;height:40px"
            onclick="window.clicks = (window.clicks || 0) + 1"
            onkeydown="window.keys = (window.keys || 0) + 1">Inner</button></body>'></iframe>
        </body></html>
        """)
        for _ in 0..<40 {
            let ready = try? await page(tab, "return document.getElementById('f').contentDocument?.getElementById('ib') ? '1' : '0'")
            if ready == "1" { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let innerRef = try ref(snapshot["elements"] as? String ?? "", labeled: "\"Inner\"")

        let shot = await store.performRPCAction("screenshot", params: [:])
        #expect(shot["ok"] as? Bool == true)
        let clickedAt = await store.performRPCAction("click_at", params: ["x": 50, "y": 30])
        #expect(clickedAt["ok"] as? Bool == true, "\(clickedAt)")
        #expect(clickedAt["input"] as? String == "js", "\(clickedAt)")
        #expect(try await page(tab, "return String(document.getElementById('f').contentWindow.clicks || 0)") == "1")

        let pressed = await store.performRPCAction("press", params: ["ref": innerRef, "key": "Escape"])
        #expect(pressed["ok"] as? Bool == true, "\(pressed)")
        #expect(pressed["input"] as? String == "js", "\(pressed)")
        #expect(try await page(tab, "return String(document.getElementById('f').contentWindow.keys || 0)") == "1")
    }

    @Test func pressSecurityAndNonAsciiEdgeCases() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        let (window, terminal) = host(tab)
        defer { window.close() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <html><body style="margin:0">
        <input id="lead" aria-label="Lead" value="old" style="position:absolute;left:20px;top:20px;width:160px;height:28px">
        <form onsubmit="event.preventDefault(); document.body.dataset.submitted = document.getElementById('pure').value">
          <input id="pure" aria-label="Pure" value="old" style="position:absolute;left:20px;top:60px;width:160px;height:28px">
        </form>
        <input id="mut" aria-label="Mutate" value="safe" style="position:absolute;left:20px;top:110px;width:160px;height:28px">
        <input id="beforePw" aria-label="Note" value="" style="position:absolute;left:20px;top:150px;width:160px;height:28px">
        <input id="pw" type="password" aria-label="Secret" value="topsecret" style="position:absolute;left:20px;top:190px;width:160px;height:28px">
        <script>
          mut.addEventListener('keydown', e => { if (e.key === 'ArrowDown') mut.value = 'injected-secret'; });
        </script>
        </body></html>
        """)
        // Use `tab.performAgentAction` directly because this fixture includes `<input type="password">`,
        // which would trigger the store's auth-wall pause waiting for human resume.
        let snapshot = await tab.performAgentAction("snapshot", params: [:])
        let elements = snapshot["elements"] as? String ?? ""
        let leadRef = try ref(elements, labeled: "\"Lead\"")
        let pureRef = try ref(elements, labeled: "\"Pure\"")
        let mutRef = try ref(elements, labeled: "\"Mutate\"")
        let beforePwRef = try ref(elements, labeled: "\"Note\"")
        let pwRef = try ref(elements, labeled: "\"Secret\"")

        // Leading non-ASCII replaces existing text cleanly.
        let typedLead = await tab.performAgentAction("type", params: ["ref": leadRef, "text": "éabc"])
        #expect(typedLead["ok"] as? Bool == true && typedLead["input"] as? String == "native", "\(typedLead)")
        #expect(try await page(tab, "return document.getElementById('lead').value") == "éabc")

        // Pure non-ASCII with submit: true commits text and submits the form.
        let typedPure = await tab.performAgentAction("type", params: ["ref": pureRef, "text": "日本語", "submit": true])
        #expect(typedPure["ok"] as? Bool == true && typedPure["input"] as? String == "native", "\(typedPure)")
        #expect(try await page(tab, "return document.body.dataset.submitted ?? ''") == "日本語")

        // Pressing a key that mutates an editable field taints it fail-closed (so later interactions refuse it).
        let pressedMut = await tab.performAgentAction("press", params: ["ref": mutRef, "key": "ArrowDown"])
        #expect(pressedMut["ok"] as? Bool == true && pressedMut["input"] as? String == "native", "\(pressedMut)")
        let afterMut = await tab.performAgentAction("snapshot", params: [:])
        #expect(!((afterMut["elements"] as? String)?.contains("injected-secret") == true), "\(afterMut)")
        let afterTaintRefused = await tab.performAgentAction("press", params: ["ref": mutRef, "key": "Tab"])
        #expect(afterTaintRefused["ok"] as? Bool == false, "\(afterTaintRefused)")

        // Native Tab from an input adjacent to a password field never leaves focus on the password.
        let pressedTab = await tab.performAgentAction("press", params: ["ref": beforePwRef, "key": "Tab"])
        #expect(pressedTab["ok"] as? Bool == true, "\(pressedTab)")
        #expect(try await page(tab, "return document.activeElement?.id ?? ''") != "pw")

        // Direct press on a password field is refused.
        let refusedPw = await tab.performAgentAction("press", params: ["ref": pwRef, "key": "Enter"])
        #expect(refusedPw["ok"] as? Bool == false, "\(refusedPw)")
        #expect(window.firstResponder === terminal)
    }

    @Test func typingAccentedSymbolsAndEmojiPreservesOrderInInputAndContentEditable() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        let (window, terminal) = host(tab)
        defer { window.close() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <html><body style="margin:0">
        <input id="i" aria-label="Text" style="position:absolute;left:20px;top:20px;width:300px;height:30px">
        <div id="ce" role="textbox" aria-label="Editor" contenteditable="true"
             style="position:absolute;left:20px;top:80px;width:300px;height:40px">old</div>
        <script>
          window.keyEvents = [];
          window.inputTrusted = [];
          for (const el of [i, ce]) {
            el.addEventListener('keydown', e => keyEvents.push(e.key + ':' + e.code + ':' + e.isTrusted));
            el.addEventListener('input', e => inputTrusted.push(e.isTrusted));
          }
        </script>
        </body></html>
        """)
        let sample = "Café 😀 € — naïve 日本語"
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let elements = snapshot["elements"] as? String ?? ""
        let inputRef = try ref(elements, labeled: "\"Text\"")
        let editorRef = try ref(elements, labeled: "\"Editor\"")

        let typedInput = await store.performRPCAction("type", params: ["ref": inputRef, "text": sample])
        #expect(typedInput["ok"] as? Bool == true, "\(typedInput)")
        #expect(typedInput["input"] as? String == "native", "\(typedInput)")
        let gotInput = try await page(tab, "return document.getElementById('i').value")
        #expect(gotInput == sample, "got: \(gotInput)")

        let typedEditor = await store.performRPCAction("type", params: ["ref": editorRef, "text": sample])
        #expect(typedEditor["ok"] as? Bool == true, "\(typedEditor)")
        #expect(typedEditor["input"] as? String == "native", "\(typedEditor)")
        let gotEditor = try await page(tab, "return document.getElementById('ce').textContent")
        #expect(gotEditor == sample, "got: \(gotEditor)")

        // All input events were trusted and no bogus Unidentified keydowns were sent for non-ASCII.
        #expect(try await page(tab, "return String(inputTrusted.length > 0 && inputTrusted.every(Boolean))") == "true")
        #expect(try await page(tab, "return String(keyEvents.some(k => k.startsWith('Unidentified:')))") == "false")
        // Exact echo stays untainted so snapshots can read it back.
        let after = await store.performRPCAction("snapshot", params: [:])
        #expect((after["elements"] as? String)?.contains("value=\"\(sample)\"") == true, "\(after)")
        #expect(window.firstResponder === terminal)
    }

    @Test func nativePressHoverDragAndClickAtWithFallbacks() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        let (window, terminal) = host(tab)
        defer { window.close() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <html><body style="margin:0">
        <button id="btn" style="position:absolute;left:20px;top:20px;width:100px;height:36px">Run</button>
        <input id="inp" aria-label="Search" style="position:absolute;left:150px;top:20px;width:150px;height:30px">
        <div id="plain" tabindex="-1" style="position:absolute;left:330px;top:20px;width:80px;height:30px">Box</div>
        <div id="knob" role="button" aria-label="Knob"
             style="position:absolute;left:20px;top:100px;width:60px;height:40px;background:blue">Knob</div>
        <div id="slot" role="button" aria-label="Slot"
             style="position:absolute;left:220px;top:100px;width:60px;height:40px;background:green">Slot</div>
        <div id="hsrc" role="button" aria-label="Card" draggable="true"
             style="position:absolute;left:20px;top:180px;width:60px;height:40px;background:red">Card</div>
        <div id="hdst" role="button" aria-label="Bin"
             style="position:absolute;left:220px;top:180px;width:60px;height:40px;background:yellow">Bin</div>
        <select id="sel" aria-label="Size" style="position:absolute;left:20px;top:260px;width:100px;height:30px">
          <option>S</option><option>M</option>
        </select>
        <script>
          window.events = [];
          btn.addEventListener('keydown', e => events.push('btn:kd:' + e.key + ':' + e.isTrusted));
          btn.addEventListener('click', e => events.push('btn:click:' + e.isTrusted));
          btn.addEventListener('mouseenter', e => events.push('btn:hover'));
          inp.addEventListener('keydown', e => events.push('inp:kd:' + e.key + ':' + e.shiftKey + ':' + e.metaKey + ':' + e.isTrusted));
          knob.addEventListener('mousedown', e => events.push('knob:md:' + e.isTrusted));
          slot.addEventListener('mousemove', e => events.push('slot:mm:' + e.isTrusted));
          slot.addEventListener('mouseup', e => events.push('slot:mu:' + e.isTrusted));
          hdst.addEventListener('dragover', e => e.preventDefault());
          hdst.addEventListener('drop', e => events.push('hdst:drop:' + e.isTrusted));
        </script>
        </body></html>
        """)
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let elements = snapshot["elements"] as? String ?? ""
        let btnRef = try ref(elements, labeled: "\"Run\"")
        let inpRef = try ref(elements, labeled: "\"Search\"")
        let knobRef = try ref(elements, labeled: "\"Knob\"")
        let slotRef = try ref(elements, labeled: "\"Slot\"")
        let cardRef = try ref(elements, labeled: "\"Card\"")
        let binRef = try ref(elements, labeled: "\"Bin\"")

        // Native press Enter on button fires trusted keydown + click without taking user focus.
        let pressedEnter = await store.performRPCAction("press", params: ["ref": btnRef, "key": "Enter"])
        #expect(pressedEnter["ok"] as? Bool == true, "\(pressedEnter)")
        #expect(pressedEnter["input"] as? String == "native", "\(pressedEnter)")
        let afterEnter = try await page(tab, "return JSON.stringify(events.splice(0))")
        #expect(afterEnter.contains("btn:kd:Enter:true") && afterEnter.contains("btn:click:true"), "\(afterEnter)")
        #expect(window.firstResponder === terminal)

        // Native press ArrowDown on input fires trusted keydown.
        let pressedDown = await store.performRPCAction("press", params: ["ref": inpRef, "key": "ArrowDown"])
        #expect(pressedDown["ok"] as? Bool == true && pressedDown["input"] as? String == "native", "\(pressedDown)")
        let afterDown = try await page(tab, "return JSON.stringify(events.splice(0))")
        #expect(afterDown.contains("inp:kd:ArrowDown:false:false:true"), "\(afterDown)")

        // Command chords fall back to synthetic JS (never fall through to app menus).
        let pressedMeta = await store.performRPCAction("press", params: ["ref": inpRef, "key": "Meta+k"])
        #expect(pressedMeta["ok"] as? Bool == true && pressedMeta["input"] as? String == "js", "\(pressedMeta)")
        #expect((pressedMeta["message"] as? String)?.contains("Command") == true, "\(pressedMeta)")

        // Hover reaches the element (falling back cleanly to JS if WebKit drops non-key mouseMoved).
        let hovered = await store.performRPCAction("hover", params: ["ref": btnRef])
        #expect(hovered["ok"] as? Bool == true, "\(hovered)")
        let afterHover = try await page(tab, "return JSON.stringify(events.splice(0))")
        #expect(afterHover.contains("btn:hover"), "\(afterHover)")

        // Pointer drag (non-draggable) runs natively with trusted mousedown/mousemove/mouseup.
        let draggedPointer = await store.performRPCAction("drag", params: ["ref": knobRef, "target": slotRef])
        #expect(draggedPointer["ok"] as? Bool == true, "\(draggedPointer)")
        #expect(draggedPointer["input"] as? String == "native", "\(draggedPointer)")
        let afterPointerDrag = try await page(tab, "return JSON.stringify(events.splice(0))")
        #expect(afterPointerDrag.contains("knob:md:true") && afterPointerDrag.contains("slot:mu:true"), "\(afterPointerDrag)")

        // HTML5 draggable="true" falls back to synthetic DragEvent dispatch so drop fires.
        let draggedHtml5 = await store.performRPCAction("drag", params: ["ref": cardRef, "target": binRef])
        #expect(draggedHtml5["ok"] as? Bool == true, "\(draggedHtml5)")
        #expect(draggedHtml5["input"] as? String == "js", "\(draggedHtml5)")
        #expect((draggedHtml5["message"] as? String)?.contains("HTML5 draggable") == true, "\(draggedHtml5)")
        let afterHtml5Drag = try await page(tab, "return JSON.stringify(events.splice(0))")
        #expect(afterHtml5Drag.contains("hdst:drop:false"), "\(afterHtml5Drag)")

        // click_at uses native input after a screenshot, consumes capture, and falls back on <select>.
        let shot1 = await store.performRPCAction("screenshot", params: [:])
        #expect(shot1["ok"] as? Bool == true)
        let clickAtBtn = await store.performRPCAction("click_at", params: ["x": 60, "y": 38])
        #expect(clickAtBtn["ok"] as? Bool == true && clickAtBtn["input"] as? String == "native", "\(clickAtBtn)")
        let afterClickAt = try await page(tab, "return JSON.stringify(events.splice(0))")
        #expect(afterClickAt.contains("btn:click:true"), "\(afterClickAt)")
        // Capture was consumed by the native click_at.
        let staleClickAt = await store.performRPCAction("click_at", params: ["x": 60, "y": 38])
        #expect(staleClickAt["ok"] as? Bool == false, "\(staleClickAt)")

        // On a <select>, native click_at leaves capture intact so JS fallback succeeds.
        let shot2 = await store.performRPCAction("screenshot", params: [:])
        #expect(shot2["ok"] as? Bool == true)
        let clickAtSelect = await store.performRPCAction("click_at", params: ["x": 60, "y": 275])
        #expect(clickAtSelect["ok"] as? Bool == true && clickAtSelect["input"] as? String == "js", "\(clickAtSelect)")
        #expect((clickAtSelect["message"] as? String)?.contains("native popup") == true, "\(clickAtSelect)")
        #expect(window.firstResponder === terminal)
    }

    @Test func selectMenusStayOnSyntheticEvents() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        let (window, _) = host(tab)
        defer { window.close() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<select aria-label=\"Size\"><option>S</option></select>")
        let elements = await store.performRPCAction("snapshot", params: [:])["elements"] as? String ?? ""
        let clicked = await store.performRPCAction("click", params: ["ref": try ref(elements, labeled: "\"Size\"")])
        #expect(clicked["input"] as? String == "js")
        #expect((clicked["message"] as? String)?.contains("native popup") == true, "\(clicked)")
    }

    @Test func controlCharactersAndTextareaSubmitStaySafe() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        let (window, terminal) = host(tab)
        defer { window.close() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <form onsubmit="event.preventDefault(); document.body.dataset.sent = '1'">
        <textarea id="t" aria-label="Note"></textarea><input aria-label="Other"></form>
        """)
        let elements = await store.performRPCAction("snapshot", params: [:])["elements"] as? String ?? ""
        let note = try ref(elements, labeled: "\"Note\"")
        // A Tab would move focus to the next field mid-text, so it goes through the bridge.
        let tabbed = await store.performRPCAction("type", params: ["ref": note, "text": "a\tb"])
        #expect(tabbed["input"] as? String == "js", "\(tabbed)")
        #expect((tabbed["message"] as? String)?.contains("control characters") == true)
        // In a textarea, submit submits the form instead of typing a newline.
        let sent = await store.performRPCAction("type", params: ["ref": note, "text": "hi", "submit": true])
        #expect(sent["input"] as? String == "native", "\(sent)")
        #expect(try await page(tab, "return document.getElementById('t').value") == "hi")
        #expect(try await page(tab, "return document.body.dataset.sent ?? ''") == "1")
        #expect(window.firstResponder === terminal)
    }

    @Test func waitConditionsRefuseFrameRefs() {
        #expect(PCodeInspectorBrowserStore.waitError(["ref": "@f2:e5", "state": "hidden"]) != nil)
        #expect(PCodeInspectorBrowserStore.waitError(["ref": "@e5", "state": "hidden"]) == nil)
    }

    // MARK: - Cross-origin frames

    @Test func crossOriginFrameIsInTheSnapshotAndActionable() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/pay": """
            <body style="margin:0">
            <button id="pay" style="margin:20px" onclick="document.body.dataset.paid = String(event.isTrusted)">Pay now</button>
            <input id="name" aria-label="Card name">
            <input type="password" aria-label="PIN" value="1234">
            </body>
            """,
        ])
        defer { server.stop() }
        let port = server.port
        server.setPage("/top", """
        <body style="margin:0"><h1>Shop</h1>
        <iframe src="http://127.0.0.1:\(port)/pay" style="margin-left:60px;width:400px;height:200px;border:3px solid black"></iframe>
        </body>
        """)
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        let (window, _) = host(tab)
        defer { window.close() }
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(port)/top")!))

        var elements = ""
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 100_000_000)
            elements = await store.performRPCAction("snapshot", params: [:])["elements"] as? String ?? ""
            if elements.contains("Pay now") { break }
        }
        #expect(elements.contains("[frame f") && elements.contains("http://127.0.0.1:\(port)]"), "\(elements)")
        let pay = try ref(elements, labeled: "\"Pay now\"")
        let name = try ref(elements, labeled: "\"Card name\"")
        #expect(pay.hasPrefix("@f") && pay.contains(":e"))
        // The frame's sensitive field stays redacted and refused.
        #expect(elements.contains("[REDACTED]") && !elements.contains("1234"))
        let pin = try ref(elements, labeled: "\"PIN\"")
        let refused = await store.performRPCAction("type", params: ["ref": pin, "text": "0000"])
        #expect(refused["ok"] as? Bool == false)

        let frame = try #require(tab.registeredFrames.values.first?.frameInfo)
        let clicked = await store.performRPCAction("click", params: ["ref": pay])
        #expect(clicked["input"] as? String == "native", "\(clicked)")
        #expect(try await page(tab, "return document.body.dataset.paid ?? 'none'", in: frame) == "true")

        let typed = await store.performRPCAction("type", params: ["ref": name, "text": "Ada"])
        #expect(typed["ok"] as? Bool == true, "\(typed)")
        #expect(try await page(tab, "return document.getElementById('name').value", in: frame) == "Ada")

        // Cross-origin frame press uses synthetic dispatch so a focused main-frame control never
        // receives a stray trusted keypress.
        _ = try await page(tab, """
            const b = document.createElement('button');
            b.id = 'top-btn';
            b.onclick = () => { document.body.dataset.topClicked = '1'; };
            document.body.appendChild(b);
            b.focus();
            """)
        _ = try await page(tab, "document.body.dataset.paid = 'reset'", in: frame)
        let framePress = await store.performRPCAction("press", params: ["ref": pay, "key": "Enter"])
        #expect(framePress["ok"] as? Bool == true && framePress["input"] as? String == "js", "\(framePress)")
        #expect(try await page(tab, "return document.body.dataset.paid ?? 'none'", in: frame) == "false")
        #expect(try await page(tab, "return document.body.dataset.topClicked ?? 'none'") == "none")

        // Cross-origin frame refs work natively even after detaching (background tab stage),
        // and still fall back cleanly to synthetic JS when native input is unavailable (hidden view).
        tab.webView.removeFromSuperview()
        let bgClick = await store.performRPCAction("click", params: ["ref": pay])
        #expect(bgClick["input"] as? String == "native", "\(bgClick)")
        #expect(try await page(tab, "return document.body.dataset.paid ?? 'none'", in: frame) == "true")

        let (hiddenWindow, _) = host(tab)
        defer { hiddenWindow.close() }
        tab.webView.isHidden = true
        let fallback = await store.performRPCAction("click", params: ["ref": pay])
        #expect(fallback["input"] as? String == "js", "\(fallback)")
        #expect(try await page(tab, "return document.body.dataset.paid ?? 'none'", in: frame) == "false")
        tab.webView.isHidden = false
        let scoped = await store.performRPCAction("snapshot", params: ["ref": name])
        #expect((scoped["elements"] as? String)?.contains("value=\"Ada\"") == true, "\(scoped)")
        let bogus = await store.performRPCAction("click", params: ["ref": "@f999:e1"])
        #expect(bogus["ok"] as? Bool == false)
    }

    // MARK: - Closed shadow roots

    @Test func closedShadowRootControlsAreFoundAndPagesSeeNoChange() async throws {
        guard #available(macOS 27.0, *) else { return }
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <div id="host"></div>
        <script>
          const root = document.getElementById('host').attachShadow({mode: 'closed'});
          root.innerHTML = '<button>Secret door</button>';
          root.querySelector('button').onclick = () => { document.body.dataset.door = 'open'; };
        </script>
        """)
        let elements = await store.performRPCAction("snapshot", params: [:])["elements"] as? String ?? ""
        #expect(elements.contains("\"Secret door\" (shadow)"), "\(elements)")
        let clicked = await store.performRPCAction("click", params: ["ref": try ref(elements, labeled: "Secret door")])
        #expect(clicked["ok"] as? Bool == true, "\(clicked)")
        #expect(try await page(tab, "return document.body.dataset.door ?? 'shut'") == "open")
        #expect(try await page(tab, "return String(document.getElementById('host').shadowRoot)") == "null")
    }

    // MARK: - Units

    @Test func frameQualifiedRefsParse() {
        typealias Ref = PCodeBrowserAgentReach.Ref
        #expect(Ref("@e4") == Ref("@e4"))
        #expect(Ref("@e4")?.frameID == nil && Ref("e4")?.local == "e4")
        #expect(Ref("@f3:e12")?.frameID == 3 && Ref("@f3:e12")?.local == "@e12")
        #expect(Ref("f3:e12")?.frameID == 3)
        #expect(Ref("@f0:e1") == nil && Ref("@f03:e1") == nil && Ref("@f3:x1") == nil && Ref("@f3:e") == nil)
        #expect(Ref.qualified("@e7", frameID: 2) == "@f2:e7")
        #expect(PCodeBrowserAgentReach.qualifyRows("@e1 [button] \"A\"\njunk\n@e2 [link] \"B\"", frameID: 5)
            == ["@f5:e1 [button] \"A\"", "@f5:e2 [link] \"B\""])
    }

    @Test func keystrokesFollowTheANSILayout() {
        typealias Keystroke = PCodeBrowserNativeInput.Keystroke
        #expect(Keystroke(typing: "a")?.keyCode == 0x00 && Keystroke(typing: "a")?.modifiers == [])
        #expect(Keystroke(typing: "A")?.keyCode == 0x00 && Keystroke(typing: "A")?.modifiers == [.shift])
        let bang = Keystroke(typing: "!")
        #expect(bang?.keyCode == 0x12 && bang?.modifiers == [.shift] && bang?.charactersIgnoringModifiers == "1")
        #expect(Keystroke(typing: "\r")?.keyCode == 0x24)
        // No US key types these: they're committed as text, not sent with a made-up key code.
        for text in ["é", "É", "ß", "€", "—", "😀", "👍🏽", "🇫🇷", "中"] {
            #expect(Keystroke(typing: text) == nil, "\(text)")
        }
        // Mixed strings split into alternating keystroke runs and batched text runs, and CRLF
        // normalizes to Return rather than falling into commitText.
        let segments = PCodeBrowserNativeInput.typeSegments(for: "Caf\u{e9} \u{1f600}\u{1f389}hi\r\n")
        #expect(segments.count == 5, "\(segments)")
        if case .keys(let k0) = segments[0] { #expect(k0.count == 3) } else { Issue.record("expected keys") }
        #expect(segments[1] == .text("é"))
        if case .keys(let k2) = segments[2] { #expect(k2.count == 1) } else { Issue.record("expected space key") }
        #expect(segments[3] == .text("😀🎉"))
        if case .keys(let k4) = segments[4] { #expect(k4.count == 3 && k4.last?.keyCode == 0x24) } else { Issue.record("expected keys + Return") }
    }

    @Test func pressCombosParseToKeystrokes() throws {
        typealias Keystroke = PCodeBrowserNativeInput.Keystroke
        let enter = try Keystroke.parse("Enter")
        #expect(enter.characters == "\r" && enter.keyCode == 0x24 && enter.modifiers == [])
        let backTab = try Keystroke.parse("Shift+Tab")
        #expect(backTab.characters == "\u{19}" && backTab.charactersIgnoringModifiers == "\t")
        #expect(backTab.keyCode == 0x30 && backTab.modifiers == [.shift])
        let down = try Keystroke.parse("ArrowDown")
        #expect(down.keyCode == 0x7D && down.modifiers == [.function, .numericPad])
        #expect(down.characters.unicodeScalars.first?.value == UInt32(NSDownArrowFunctionKey))
        let ctrlA = try Keystroke.parse("Control+a")
        #expect(ctrlA.characters == "\u{1}" && ctrlA.charactersIgnoringModifiers == "a" && ctrlA.modifiers == [.control])
        #expect(try Keystroke.parse("Control+@").characters == "\u{0}")
        #expect(try Keystroke.parse("Control+^").characters == "\u{1e}")
        #expect(try Keystroke.parse("Control+_").characters == "\u{1f}")
        let shiftA = try Keystroke.parse("Shift+a")
        #expect(shiftA.characters == "A" && shiftA.charactersIgnoringModifiers == "A")
        #expect(try Keystroke.parse("Escape").keyCode == 0x35)
        #expect(try Keystroke.parse("Space").characters == " ")
        #expect(try Keystroke.parse("F5").keyCode == 0x60)
        #expect(try Keystroke.parse("Alt+ArrowLeft").modifiers.contains(.option))
        #expect(try Keystroke.parse("+").charactersIgnoringModifiers == "=")
        #expect(try Keystroke.parse("Shift++").modifiers.contains(.shift))
        #expect(throws: Keystroke.Unsupported.self) { try Keystroke.parse("++") }
        #expect(throws: Keystroke.Unsupported.self) { try Keystroke.parse("+Shift++") }
        #expect(throws: Keystroke.Unsupported.self) { try Keystroke.parse("Meta+a") }
        #expect(throws: Keystroke.Unsupported.self) { try Keystroke.parse("Hyper+a") }
        #expect(throws: Keystroke.Unsupported.self) { try Keystroke.parse("é") }
        #expect(throws: Keystroke.Unsupported.self) { try Keystroke.parse("MediaPlay") }
    }

    // MARK: - H2, M3, M4, L2, L4

    @Test func cmdVAndEditActionsDuringKeepingUserFocusRouteToSavedResponder() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        let (window, terminal) = host(tab)
        defer { window.close() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <html><body><input id="q" aria-label="Search" value=""></body></html>
        """)
        let webView = try #require(tab.webView as? PCodeBrowserWebView)
        terminal.string = ""
        #expect(window.firstResponder === terminal)

        let pasteboard = NSPasteboard.general
        let priorString = pasteboard.string(forType: .string)
        pasteboard.clearContents()
        pasteboard.setString("SECRET-TOKEN", forType: .string)
        defer {
            pasteboard.clearContents()
            if let priorString { pasteboard.setString(priorString, forType: .string) }
        }

        _ = await tab.keepingUserFocus {
            // Simulate WebKit taking first responder while the agent drives native typing.
            window.makeFirstResponder(webView)
            #expect(window.firstResponder === webView)
            _ = try? await webView.callAsyncJavaScript(
                "document.getElementById('q').focus()", contentWorld: .page)

            // 1. Direct Edit-menu paste targeting the guarded web view routes to `terminal`.
            webView.paste(nil)
            #expect(terminal.string == "SECRET-TOKEN")
            #expect(window.firstResponder === terminal)

            // 2. Cmd+V key equivalent targeting the guarded web view restores `terminal` and never
            //    reaches the web view.
            window.makeFirstResponder(webView)
            let cmdV = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "v",
                charactersIgnoringModifiers: "v",
                isARepeat: false,
                keyCode: 0x09
            )!
            _ = webView.performKeyEquivalent(with: cmdV)
            #expect(window.firstResponder === terminal)
            return ["ok": true]
        }

        #expect(try await page(tab, "return document.getElementById('q').value") == "")
        #expect(window.firstResponder === terminal)
    }

    @Test func nativeTypeMismatchMarksFieldPrivateWithoutExtensions() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        let (window, _) = host(tab)
        defer { window.close() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <html><body>
        <input id="f" aria-label="Code" value="">
        <script>
          f.addEventListener('input', () => { f.value = 'SECRET-INJECTED'; });
        </script>
        </body></html>
        """)
        let before = await store.performRPCAction("snapshot", params: [:])
        let field = try ref(before["elements"] as? String ?? "", labeled: "\"Code\"")
        let typed = await store.performRPCAction("type", params: ["ref": field, "text": "abc"])
        #expect(typed["ok"] as? Bool == true)
        #expect(typed["input"] as? String == "native")

        // Because the value at nativeFinish didn't match what the agent typed, the field is marked
        // private and redacted from snapshots even without browser extensions.
        let after = await store.performRPCAction("snapshot", params: [:])
        let elements = after["elements"] as? String ?? ""
        #expect(elements.contains("[REDACTED]"), "\(elements)")
        #expect(!elements.contains("SECRET-INJECTED"), "\(elements)")
    }

    @Test func concurrentFocusGuardsShareRefcountAndNeverSaveWebView() throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tabA = store.activeTab
        let tabB = store.newTab(activate: false)
        let (window, terminal) = host(tabA)
        defer { window.close() }
        tabB.webView.frame = NSRect(x: 400, y: 0, width: 400, height: 600)
        window.contentView?.addSubview(tabB.webView)
        let webViewA = try #require(tabA.webView as? PCodeBrowserWebView)
        let webViewB = try #require(tabB.webView as? PCodeBrowserWebView)

        window.makeFirstResponder(terminal)
        let sessionA = PCodeBrowserFocusGuard.shared.begin(for: webViewA)
        #expect(sessionA != nil)
        // Tab A's native typing makes webViewA first responder.
        window.makeFirstResponder(webViewA)
        // Tab B enters guard concurrently: must keep `terminal` as saved responder, never `webViewA`.
        let sessionB = PCodeBrowserFocusGuard.shared.begin(for: webViewB)
        #expect(sessionB != nil)
        #expect(PCodeBrowserFocusGuard.shared.savedResponder(for: webViewB) === terminal)
        #expect(PCodeBrowserFocusGuard.shared.savedResponder(for: webViewA) === terminal)

        // Ending session A leaves session B guarding with `terminal` preserved.
        PCodeBrowserFocusGuard.shared.end(sessionA)
        #expect(PCodeBrowserFocusGuard.shared.isGuarding(webViewB))
        #expect(PCodeBrowserFocusGuard.shared.savedResponder(for: webViewB) === terminal)

        window.makeFirstResponder(webViewB)
        PCodeBrowserFocusGuard.shared.end(sessionB)
        #expect(window.firstResponder === terminal)
        #expect(!PCodeBrowserFocusGuard.shared.isGuarding(webViewB))

        // Starting a fresh guard when the same webView is already first responder returns nil.
        window.makeFirstResponder(webViewB)
        let sameViewSession = PCodeBrowserFocusGuard.shared.begin(for: webViewB)
        #expect(sameViewSession == nil)
        #expect(!PCodeBrowserFocusGuard.shared.isGuarding(webViewB))

        // In split view, if the user is typing in unguarded webViewA while webViewB starts an
        // agent action, webViewB guards webViewA; if webViewA also becomes guarded concurrently,
        // savedResponder returns nil so input is never routed into a guarded web view.
        window.makeFirstResponder(webViewA)
        let splitSessionB = PCodeBrowserFocusGuard.shared.begin(for: webViewB)
        #expect(splitSessionB != nil)
        #expect(PCodeBrowserFocusGuard.shared.savedResponder(for: webViewB) === webViewA)
        let splitSessionA = PCodeBrowserFocusGuard.shared.begin(for: webViewA)
        #expect(splitSessionA != nil)
        #expect(PCodeBrowserFocusGuard.shared.savedResponder(for: webViewB) == nil)
        #expect(PCodeBrowserFocusGuard.shared.savedResponder(for: webViewA) == nil)
        PCodeBrowserFocusGuard.shared.end(splitSessionA)
        PCodeBrowserFocusGuard.shared.end(splitSessionB)
        #expect(!PCodeBrowserFocusGuard.shared.isGuarding(webViewB))
    }

    @Test func performKeyEquivalentDoesNotRecurseWhenSavedResponderIsAncestorView() throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        let (window, _) = host(tab)
        defer { window.close() }
        let webView = try #require(tab.webView as? PCodeBrowserWebView)
        let contentView = try #require(window.contentView)

        // Focus an ancestor view of the webView (e.g. contentView/NSHostingView/NSSplitView).
        window.makeFirstResponder(contentView)
        let session = PCodeBrowserFocusGuard.shared.begin(for: webView)
        defer { PCodeBrowserFocusGuard.shared.end(session) }
        #expect(session != nil)

        window.makeFirstResponder(webView)
        let cmdV = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "v",
            charactersIgnoringModifiers: "v",
            isARepeat: false,
            keyCode: 0x09
        )!
        // Must not recurse into contentView.performKeyEquivalent -> webView.performKeyEquivalent.
        let handled = webView.performKeyEquivalent(with: cmdV)
        #expect(!handled)
        #expect(window.firstResponder !== webView)
    }

    @Test func focusGuardFailsClosedWhenSavedResponderDeallocates() throws {
        final class EphemeralResponderView: NSView {
            override var acceptsFirstResponder: Bool { true }
        }
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        let (window, _) = host(tab)
        defer { window.close() }
        let webView = try #require(tab.webView as? PCodeBrowserWebView)

        var session: PCodeBrowserFocusGuard.Session?
        autoreleasepool {
            let ephemeral = EphemeralResponderView(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
            window.contentView?.addSubview(ephemeral)
            window.makeFirstResponder(ephemeral)
            session = PCodeBrowserFocusGuard.shared.begin(for: webView)
            window.makeFirstResponder(webView)
            ephemeral.removeFromSuperview()
        }
        defer { PCodeBrowserFocusGuard.shared.end(session) }
        #expect(session != nil)

        #expect(PCodeBrowserFocusGuard.shared.isGuarding(webView))
        #expect(PCodeBrowserFocusGuard.shared.savedResponder(for: webView) == nil)
        #expect(PCodeBrowserFocusGuard.shared.actionTarget(for: #selector(NSText.paste(_:)), sender: nil, from: webView) == nil)
    }

    @Test func blockedCrossOriginFrameShowsPlaceholderAndRefusesActions() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/bank": """
            <body style="margin:0">
            <button id="send">Wire Funds</button>
            <p>Secret Balance $9999</p>
            </body>
            """,
        ])
        defer { server.stop() }
        let port = server.port
        server.setPage("/top", """
        <body style="margin:0"><h1>Portal</h1>
        <iframe src="http://127.0.0.1:\(port)/bank" style="width:400px;height:200px"></iframe>
        </body>
        """)
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        settings.setTrustMode(.defaultTrusted)
        settings.addBlocked("bank.example")
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let tab = store.activeTab
        let (window, _) = host(tab)
        defer { window.close() }
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(port)/top")!))

        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if !tab.registeredFrames.isEmpty { break }
        }
        let token = try #require(tab.registeredFrames.keys.first)
        let original = try #require(tab.registeredFrames[token])
        // Re-tag the real WKFrameInfo with a blocked origin to exercise M3 end-to-end without DNS.
        tab.registeredFrames[token] = PCodeBrowserTab.RegisteredFrame(
            frameInfo: original.frameInfo,
            origin: "https://bank.example",
            order: original.order
        )
        let frameRef = "@f\(original.order):e1"

        let shot = await store.performRPCAction("snapshot", params: [:])
        let elements = shot["elements"] as? String ?? ""
        let text = shot["text"] as? String ?? ""
        #expect(elements.contains("[frame f\(original.order) https://bank.example: blocked for agent]"), "\(elements)")
        #expect(!elements.contains("Wire Funds"), "\(elements)")
        #expect(!text.contains("Secret Balance"), "\(text)")

        let clickRes = await store.performRPCAction("click", params: ["ref": frameRef])
        #expect(clickRes["ok"] as? Bool == false)
        #expect((clickRes["error"] as? String)?.contains("blocked for agent") == true, "\(clickRes)")

        let typeRes = await store.performRPCAction("type", params: ["ref": frameRef, "text": "x"])
        #expect(typeRes["ok"] as? Bool == false)
        #expect((typeRes["error"] as? String)?.contains("blocked for agent") == true, "\(typeRes)")

        let pressRes = await store.performRPCAction("press", params: ["ref": frameRef, "key": "Enter"])
        #expect(pressRes["ok"] as? Bool == false)
        #expect((pressRes["error"] as? String)?.contains("blocked for agent") == true, "\(pressRes)")

        let hoverRes = await store.performRPCAction("hover", params: ["ref": frameRef])
        #expect(hoverRes["ok"] as? Bool == false)
        #expect((hoverRes["error"] as? String)?.contains("blocked for agent") == true, "\(hoverRes)")

        let dragRes = await store.performRPCAction("drag", params: ["ref": frameRef, "target": frameRef])
        #expect(dragRes["ok"] as? Bool == false)
        #expect((dragRes["error"] as? String)?.contains("blocked for agent") == true, "\(dragRes)")

        let scopedRes = await store.performRPCAction("snapshot", params: ["ref": frameRef])
        #expect(scopedRes["ok"] as? Bool == false)
        #expect((scopedRes["error"] as? String)?.contains("blocked for agent") == true, "\(scopedRes)")

        // Removing the block restores full snapshot and interaction access.
        settings.removeBlocked("bank.example")
        let unblocked = await store.performRPCAction("snapshot", params: [:])
        let unblockedElements = unblocked["elements"] as? String ?? ""
        #expect(unblockedElements.contains("Wire Funds"), "\(unblockedElements)")
    }

    @Test func nativeInputUnavailableWhileWindowHasAttachedSheet() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        let (window, _) = host(tab)
        defer { window.close() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <button id="b" onclick="this.dataset.trusted = String(event.isTrusted)">Go</button>
        """)
        #expect(PCodeBrowserNativeInput.unavailableReason(tab.webView) == nil)

        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheet.isReleasedWhenClosed = false
        window.beginSheet(sheet, completionHandler: nil)
        defer { window.endSheet(sheet) }

        #expect(window.attachedSheet != nil)
        let reason = PCodeBrowserNativeInput.unavailableReason(tab.webView)
        #expect(reason?.contains("sheet") == true, "\(String(describing: reason))")

        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let button = try ref(snapshot["elements"] as? String ?? "", labeled: "\"Go\"")
        let clicked = await store.performRPCAction("click", params: ["ref": button])
        #expect(clicked["ok"] as? Bool == true)
        #expect(clicked["input"] as? String == "js", "\(clicked)")
        #expect((clicked["message"] as? String)?.contains("sheet") == true, "\(clicked)")
    }

    @Test func uploadRefusesCrossOriginFrameRefsWithClearError() async {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        let result = await tab.transferAction("upload", params: ["ref": "@f2:e3", "paths": []])
        #expect(result["ok"] as? Bool == false)
        let error = result["error"] as? String ?? ""
        #expect(error.contains("main-frame") && error.contains("@fN:eM"), "\(error)")
    }
}
