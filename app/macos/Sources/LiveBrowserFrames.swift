import AppKit

/// The shown page's documents. Chrome gives each frame from another site a session of its own on
/// the page's socket; everything else, web components included, is reached through the page.
///
/// What is under the pointer is Chrome's answer, not a guess at the page's layout, and is kept
/// as a handle: what is done to a control later is done to that control, wherever it has moved.
@MainActor
final class LiveBrowserFrames {
    /// Something in one of the documents. Good until its document goes.
    struct Element {
        let session: String?
        let object: String
    }

    private let page: LiveBrowserSocket
    /// Sessions of frames from other sites, by frame.
    private(set) var sessions: [String: String] = [:]

    init(page: LiveBrowserSocket) { self.page = page }

    /// `session` is a frame's, or nil for the page. `enabled` gets whether Chrome will now tell of dialogs.
    func prepare(_ session: String? = nil, enabled: ((Bool) -> Void)? = nil) {
        page.call("Page.enable", session: session) { enabled?($0 != nil) }
        page.call("Page.setInterceptFileChooserDialog", ["enabled": true], session: session)
        page.call(
            "Page.addScriptToEvaluateOnNewDocument",
            ["source": LiveBrowserClipboard.watchCopies, "runImmediately": true], session: session)
        listen(session)
        page.call(
            "Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": false, "flatten": true],
            session: session)
    }

    /// Hear of copies. Asked again after each load: a page in another process forgets it, unless
    /// `Runtime` is enabled, which sites can tell.
    func listen(_ session: String?) {
        page.call("Runtime.addBinding", ["name": LiveBrowserClipboard.binding], session: session)
    }

    func attached(_ params: [String: Any]) {
        guard let info = params["targetInfo"] as? [String: Any], info["type"] as? String == "iframe",
              let frame = info["targetId"] as? String, let session = params["sessionId"] as? String else { return }
        sessions[frame] = session
        prepare(session)
    }

    func detached(_ params: [String: Any]) {
        guard let session = params["sessionId"] as? String else { return }
        sessions = sessions.filter { $0.value != session }
    }

    /// What is at `point` of the page, down through its frames.
    func element(at point: CGPoint) async -> Element? {
        var (point, session) = (point, String?.none)
        for _ in 0..<8 {  // Frames in frames, but not without end.
            // Chrome counts from the top of the document here, not of what is scrolled to.
            // The page may say anything about how far that is.
            guard let scroll = await evaluate("[scrollX, scrollY]", in: session) as? [Double], scroll.count == 2,
                  let x = Self.whole(point.x + scroll[0]), let y = Self.whole(point.y + scroll[1]) else { return nil }
            let found = await page.ask("DOM.getNodeForLocation", [
                "x": x, "y": y, "includeUserAgentShadowDOM": true,
            ], session: session)
            guard let node = found?["backendNodeId"] as? Int else { return nil }
            if !sessions.isEmpty {
                let described = await page.ask("DOM.describeNode", ["backendNodeId": node], session: session)
                if let frame = (described?["node"] as? [String: Any])?["frameId"] as? String, let inner = sessions[frame], inner != session {
                    let box = await page.ask("DOM.getBoxModel", ["backendNodeId": node], session: session)
                    guard let corner = (box?["model"] as? [String: Any])?["content"] as? [Double], corner.count == 8 else { return nil }
                    point = CGPoint(x: point.x - corner[0], y: point.y - corner[1])
                    session = inner
                    continue
                }
            }
            let object = await page.ask("DOM.resolveNode", ["backendNodeId": node], session: session)
            return ((object?["object"] as? [String: Any])?["objectId"] as? String).map { Element(session: session, object: $0) }
        }
        return nil
    }

    static func whole(_ value: Double) -> Int? { Int32(exactly: value.rounded(.down)).map(Int.init) }

    func evaluate(_ script: String, in session: String? = nil) async -> Any? {
        let reply = await page.ask("Runtime.evaluate", ["expression": script, "returnByValue": true], session: session)
        return (reply?["result"] as? [String: Any])?["value"]
    }

    /// The value `function` returns, or promises, with `element` as its `this`.
    func run(_ function: String, on element: Element, _ arguments: [Any] = []) async -> Any? {
        await call(function, on: element, arguments, byValue: true)?["value"]
    }

    /// The object `function` returns, left in the page.
    func make(_ function: String, on element: Element) async -> Element? {
        (await call(function, on: element, [], byValue: false)?["objectId"] as? String)
            .map { Element(session: element.session, object: $0) }
    }

    private func call(_ function: String, on element: Element, _ arguments: [Any], byValue: Bool) async -> [String: Any]? {
        let reply = await page.ask("Runtime.callFunctionOn", [
            "objectId": element.object, "functionDeclaration": function, "arguments": arguments.map { ["value": $0] },
            "returnByValue": byValue, "awaitPromise": byValue,
        ], session: element.session)
        guard reply?["exceptionDetails"] == nil else { return nil }
        return reply?["result"] as? [String: Any]
    }

    /// Puts `content` on hidden Chrome's own clipboard. False where the page may not have one,
    /// as without HTTPS; nil if it never said, and may yet do it.
    func setClipboard(_ content: LiveBrowserClipboard.Content) async -> Bool? {
        // In a world of its own, so the page can't see it happen.
        let tree = await page.ask("Page.getFrameTree")
        let frame = (tree?["frameTree"] as? [String: Any])?["frame"] as? [String: Any]
        let world = await page.ask(
            "Page.createIsolatedWorld", ["frameId": frame?["id"] as? String ?? "", "worldName": "pcode"])
        guard let world = world?["executionContextId"] as? Int else { return nil }
        let reply = await page.ask("Runtime.evaluate", [
            "expression": LiveBrowserClipboard.put(content), "contextId": world,
            "awaitPromise": true, "returnByValue": true, "userGesture": true,
        ], seconds: 5)
        // Without a clipboard the script throws.
        return reply.map { ($0["result"] as? [String: Any])?["value"] as? Bool == true }
    }

    /// Wipes Chrome's clipboard by way of a page of Chrome's own, whatever state the site's is in.
    static func wipeClipboard(_ chrome: LiveBrowserSocket) async -> Bool {
        let made = await chrome.ask("Target.createTarget", ["url": "chrome://version/", "background": true])
        guard let target = made?["targetId"] as? String else { return false }
        defer { chrome.call("Target.closeTarget", ["targetId": target]) }
        let attached = await chrome.ask("Target.attachToTarget", ["targetId": target, "flatten": true])
        guard let session = attached?["sessionId"] as? String else { return false }
        _ = await chrome.ask("Emulation.setFocusEmulationEnabled", ["enabled": true], session: session)
        for _ in 0..<20 {  // Until it has loaded.
            let reply = await chrome.ask("Runtime.evaluate", [
                "expression": LiveBrowserClipboard.put(.text("")), "awaitPromise": true, "returnByValue": true, "userGesture": true,
            ], session: session)
            if (reply?["result"] as? [String: Any])?["value"] as? Bool == true { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    /// A key that only means an editing command, and returns once the page has dealt with it.
    func edit(_ command: LiveBrowserClipboard.Command) async {
        _ = await page.ask("Input.dispatchKeyEvent", command.keys[0])
        page.call("Input.dispatchKeyEvent", command.keys[1])
    }
}
