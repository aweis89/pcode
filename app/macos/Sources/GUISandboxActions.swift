import AppKit
import CoreGraphics

/// The guards every GUI action passes, as pure functions over fakeable inputs.
enum GUIGuards {
    typealias Reply = [String: Any]

    /// The node a `@gN` ref names, if it's from the latest tree, still alive, and one
    /// this session may drive.
    @MainActor
    static func node(
        for ref: String, refs: [String: GUIAXNode], allows: (pid_t) -> Bool
    ) -> Result<GUIAXNode, GUIRefusal> {
        let key = ref.hasPrefix("@") ? ref : "@" + ref
        guard let node = refs[key] else {
            return .failure(.init(.staleRef, "\(ref) isn't in the latest gui_tree."))
        }
        guard allows(node.pid) else {
            return .failure(.init(.notAllowed, "\(ref) belongs to an app this session didn't launch."))
        }
        guard node.isAlive else {
            return .failure(.init(.staleRef, "\(ref) is gone from the app."))
        }
        return .success(node)
    }

    /// Typing into a password field is never the agent's to do.
    @MainActor
    static func typingRefusal(_ node: GUIAXNode?) -> GUIRefusal? {
        guard let node, node.isSecure else { return nil }
        return .init(.secureField, "The focused field is a password field (AXSecureTextField).")
    }

    /// The focused element must be readable and not secure. When focus can't be read
    /// (an AX timeout, a Chromium app without its tree) the field could be a password
    /// one, so text is refused unless the caller already checked a ref's element.
    @MainActor
    static func focusRefusal(_ focused: GUIAXNode?, verifiedRef: Bool) -> GUIRefusal? {
        if let focused { return typingRefusal(focused) }
        if verifiedRef { return nil }
        return .init(.secureField, "Can't tell which field has focus, so it might be a password field; target a text field by its @gN ref instead.")
    }

    /// Keys that move around or dismiss, safe to press while a password field has focus.
    static let navigationKeys: Set<String> = ["return", "enter", "tab", "escape", "esc", "up", "down", "left", "right"]

    /// A global point for agent coordinates on `display`, or why not.
    static func point(x: Any?, y: Any?, display: CGRect) -> Result<CGPoint, GUIRefusal> {
        guard let x = (x as? NSNumber)?.doubleValue, let y = (y as? NSNumber)?.doubleValue else {
            return .failure(.init(.badArgs, "Give x and y as numbers."))
        }
        let size = VirtualDisplayGeometry.agentSize
        guard let point = VirtualDisplayGeometry.global(fromAgent: CGPoint(x: x, y: y), display: display) else {
            return .failure(.init(.badArgs, "(\(Int(x)), \(Int(y))) is outside the \(Int(size.width))x\(Int(size.height)) screenshot."))
        }
        return .success(point)
    }

    /// Who owns the frontmost window at a global point (`windows` front to back, as
    /// `CGWindowListCopyWindowInfo` lists them), and whether the session may drive it.
    static func owner(
        at point: CGPoint, windows: [(pid: pid_t, frame: CGRect)], allows: (pid_t) -> Bool
    ) -> Result<pid_t, GUIRefusal> {
        guard let hit = windows.first(where: { $0.frame.contains(point) }) else {
            return .failure(.init(.badArgs, "No window of this session's apps is at that point."))
        }
        guard allows(hit.pid) else {
            return .failure(.init(.notAllowed, "The window at that point belongs to an app this session didn't launch."))
        }
        return .success(hit.pid)
    }

    static func onScreenWindows() -> [(pid: pid_t, frame: CGRect)] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { info in
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0 else { return nil }
            return (pid, frame)
        }
    }
}

struct GUIRefusal: Error {
    let code: GUISandbox.Code
    let message: String
    init(_ code: GUISandbox.Code, _ message: String) {
        self.code = code
        self.message = message
    }

    @MainActor var reply: [String: Any] { GUISandbox.failure(code, message) }
}

/// One action against one session's apps on the virtual display.
@MainActor
struct GUIActionTarget {
    let session: GUISandboxSession
    let displayID: CGDirectDisplayID
    /// The display in global space.
    let bounds: CGRect
    /// Whether macOS delivers posted mouse and key events, not just presses of controls.
    let posts: Bool

    private var allows: (pid_t) -> Bool { { session.allows($0) } }

    /// Show an action on the recording, at a global point.
    private func mark(_ point: CGPoint, _ make: (CGPoint) -> GUIRecordingMark) {
        let local = VirtualDisplayGeometry.agentRect(fromGlobal: CGRect(origin: point, size: .zero), display: bounds).origin
        session.recorder?.mark(make(local))
        session.onAgentPoint?(point)
    }

    func screenshot() async -> [String: Any] {
        do {
            let png = try await VirtualDisplayCapture.png(of: displayID, onlyPIDs: Set(session.runningPIDs()))
            let size = VirtualDisplayGeometry.agentSize
            return [
                "ok": true, "png_base64": png.base64EncodedString(),
                "width": Int(size.width), "height": Int(size.height),
                "message": "Screenshot of the GUI Sandbox (\(Int(size.width))x\(Int(size.height)) px).",
            ]
        } catch {
            return GUISandbox.failure(.noDisplay, "Couldn't capture the virtual display: \(error.localizedDescription)")
        }
    }

    func tree(_ params: [String: Any]) -> [String: Any] {
        let query = params["query"] as? String
        let maxNodes = (params["max_nodes"] as? NSNumber)?.intValue ?? 120
        let windows: [GUIAXNode] = session.runningPIDs()
            // The app in use first: a big one before it could use up the element budget.
            .sorted { ($0 == session.lastPID ? 0 : 1, $0) < ($1 == session.lastPID ? 0 : 1, $1) }
            .flatMap { AXElement.application($0).windows }
        let result = GUIAXTree.build(windows: windows, display: bounds, query: query, maxNodes: maxNodes)
        session.refs = result.refs
        let text = result.lines.isEmpty ? "(no elements on the GUI Sandbox\(query.map { " matching \"\($0)\"" } ?? ""))" : result.text
        return [
            "ok": true, "tree": text, "count": result.refs.count, "truncated": result.truncated,
            "message": "\(result.refs.count) element(s)\(result.truncated ? ", truncated" : "").",
        ]
    }

    func click(_ params: [String: Any]) -> [String: Any] {
        let button = GUIInput.Button(rawValue: (params["button"] as? String) ?? "left") ?? .left
        let clicks = max(1, min((params["clicks"] as? NSNumber)?.intValue ?? 1, 3))
        let point: CGPoint, pid: pid_t
        if let ref = params["ref"] as? String {
            let node: GUIAXNode
            switch GUIGuards.node(for: ref, refs: session.refs, allows: allows) {
            case .failure(let refusal): return refusal.reply
            case .success(let value): node = value
            }
            // A plain click on a pressable element: press it through AX, which works
            // even when the app isn't frontmost.
            let pressedFrame = node.frame  // Pressing it can make it go away.
            if button == .left, clicks == 1, let element = node as? AXElement,
               element.actions.contains(kAXPressAction as String), element.perform(kAXPressAction as String) {
                if !pressedFrame.isNull { mark(CGPoint(x: pressedFrame.midX, y: pressedFrame.midY)) { .click($0) } }
                session.lastPID = node.pid
                return ["ok": true, "message": "Pressed \(ref)."]
            }
            if !posts {
                guard button == .left, clicks == 1, node.takesText, (node as? AXElement)?.focus() == true else {
                    return GUISandbox.inputFailure()
                }
                session.lastPID = node.pid
                return ["ok": true, "message": "Focused \(ref)."]
            }
            let frame = node.frame
            guard !frame.isNull, VirtualDisplayGeometry.overlaps(frame, bounds) else {
                return GUISandbox.failure(.staleRef, "\(ref) isn't on the GUI Sandbox display.")
            }
            point = VirtualDisplayGeometry.clamp(CGPoint(x: frame.midX, y: frame.midY), to: bounds.intersection(frame))
            pid = node.pid
        } else {
            switch GUIGuards.point(x: params["x"], y: params["y"], display: bounds) {
            case .failure(let refusal): return refusal.reply
            case .success(let value): point = value
            }
            switch GUIGuards.owner(at: point, windows: GUIGuards.onScreenWindows(), allows: allows) {
            case .failure(let refusal): return refusal.reply
            case .success(let value): pid = value
            }
        }
        var did = "Clicked"
        if posts {
            GUIInput.click(at: point, pid: pid, button: button, clicks: clicks)
        } else {
            guard button == .left, clicks == 1, let pressed = AXElement.press(at: point, pid: pid) else {
                return GUISandbox.inputFailure()
            }
            did = pressed
        }
        mark(point) { .click($0) }
        session.lastPID = pid
        let what = params["ref"] as? String ?? "(\(params["x"] ?? "?"), \(params["y"] ?? "?"))"
        return ["ok": true, "message": "\(did) \(what)\(clicks > 1 ? " \(clicks)x" : "")."]
    }

    func type(_ params: [String: Any]) -> [String: Any] {
        guard let text = params["text"] as? String else {
            return GUISandbox.failure(.badArgs, "Give the text to type.")
        }
        let pid: pid_t
        var named: AXElement?, replacing: AXElement?
        if let ref = params["ref"] as? String {
            let node: GUIAXNode
            switch GUIGuards.node(for: ref, refs: session.refs, allows: allows) {
            case .failure(let refusal): return refusal.reply
            case .success(let value): node = value
            }
            if let refusal = GUIGuards.typingRefusal(node) { return refusal.reply }
            (node as? AXElement)?.focus()
            named = node as? AXElement
            if node.isSingleLineField { replacing = node as? AXElement }
            pid = node.pid
        } else {
            guard let last = session.lastPID ?? session.apps.last?.pid else {
                return GUISandbox.failure(.noApp, "No app to type into.")
            }
            pid = last
        }
        guard session.allows(pid) else {
            return GUISandbox.failure(.notAllowed, "The app to type into isn't one this session launched.")
        }
        // Whatever has focus now (a ref's focus can move elsewhere) must not be secure.
        let focused = AXElement.application(pid).focusedElement
        if let refusal = GUIGuards.focusRefusal(focused, verifiedRef: params["ref"] is String) {
            return refusal.reply
        }
        let submit = params["submit"] as? Bool == true
        if !posts {
            guard let field = named ?? focused, field.takesText,
                  !submit || field.actions.contains(kAXConfirmAction as String),
                  field.fill(text, replacing: replacing != nil) else { return GUISandbox.inputFailure() }
            // The text is in: from here on nothing may ask to start over, or it goes in twice.
            let confirmed = submit && field.perform(kAXConfirmAction as String)
            session.recorder?.mark(.typed(text, submit: confirmed))
            session.lastPID = pid
            return ["ok": true, "message": "Filled in \(text.count) character(s)\(!submit ? "" : confirmed ? " and confirmed" : ", but the field didn't take Return; click the button that submits it")."]
        }
        if let replacing {
            if !replacing.selectAllText(), !replacing.value.isEmpty {
                // Keys go to whatever has focus: ⌘A there could select a whole document instead.
                guard let focused, focused.isSingleLineField || CFEqual(focused.element, replacing.element),
                      let a = GUIInput.keyCode("a") else {
                    return GUISandbox.failure(.badArgs, "Couldn't select that field's old text to replace it; click the field first, then type without a ref.")
                }
                GUIInput.press(a, flags: .maskCommand, pid: pid)
            }
            if text.isEmpty, let delete = GUIInput.keyCode("delete") { GUIInput.press(delete, pid: pid) }
        }
        GUIInput.type(text, pid: pid)
        session.recorder?.mark(.typed(text, submit: submit))
        if submit, let code = GUIInput.keyCode("return") {
            GUIInput.press(code, pid: pid)
        }
        session.lastPID = pid
        return ["ok": true, "message": "Typed \(text.count) character(s)\(submit ? " and pressed Return" : "")."]
    }

    func press(_ params: [String: Any]) -> [String: Any] {
        let key = (params["key"] as? String) ?? ""
        guard let code = GUIInput.keyCode(key) else {
            return GUISandbox.failure(.badArgs, "Unknown key \"\(key)\"; use a letter, digit, return, tab, escape, arrows, f1-f12 and so on.")
        }
        let flags: CGEventFlags
        switch GUIInput.flags((params["modifiers"] as? [String]) ?? []) {
        case .failure(let error): return GUISandbox.failure(.badArgs, error.description)
        case .success(let value): flags = value
        }
        guard let pid = session.lastPID ?? session.apps.last?.pid else {
            return GUISandbox.failure(.noApp, "No app to send keys to.")
        }
        guard session.allows(pid) else {
            return GUISandbox.failure(.notAllowed, "The app to send keys to isn't one this session launched.")
        }
        // Shortcuts with cmd or control never insert text; anything else might land in a
        // password field, so it needs a readable, non-secure focus.
        let shortcut = flags.contains(.maskCommand) || flags.contains(.maskControl)
        if !GUIGuards.navigationKeys.contains(key.lowercased()), !shortcut,
           let refusal = GUIGuards.focusRefusal(AXElement.application(pid).focusedElement, verifiedRef: false) {
            return refusal.reply
        }
        guard posts else { return GUISandbox.inputFailure() }
        GUIInput.press(code, flags: flags, pid: pid)
        session.recorder?.mark(.pressed(key, modifiers: (params["modifiers"] as? [String]) ?? []))
        let combo = ((params["modifiers"] as? [String]) ?? []) + [key]
        return ["ok": true, "message": "Pressed \(combo.joined(separator: "+"))."]
    }

    func scroll(_ params: [String: Any]) -> [String: Any] {
        let point: CGPoint, pid: pid_t
        switch GUIGuards.point(x: params["x"], y: params["y"], display: bounds) {
        case .failure(let refusal): return refusal.reply
        case .success(let value): point = value
        }
        switch GUIGuards.owner(at: point, windows: GUIGuards.onScreenWindows(), allows: allows) {
        case .failure(let refusal): return refusal.reply
        case .success(let value): pid = value
        }
        let dx = (params["dx"] as? NSNumber)?.intValue ?? 0
        let dy = (params["dy"] as? NSNumber)?.intValue ?? 0
        guard posts else { return GUISandbox.inputFailure() }
        GUIInput.scroll(at: point, pid: pid, dx: dx, dy: dy)
        mark(point) { .scroll($0) }
        session.lastPID = pid
        return ["ok": true, "message": "Scrolled by (\(dx), \(dy))."]
    }
}
