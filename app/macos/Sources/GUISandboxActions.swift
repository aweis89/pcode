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

    /// Whether the keyboard is in some other text field than the one the agent named: typed keys
    /// would go there. A field's own editor, or a web page's stand-in for it, is in the same place.
    @MainActor
    static func isElsewhere(_ focused: GUIAXNode?, named: GUIAXNode) -> Bool {
        guard let focused, focused.takesText, !named.isFocused else { return false }
        guard !named.frame.isNull, !focused.frame.isNull else { return false }
        return !VirtualDisplayGeometry.overlaps(focused.frame, named.frame)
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
        // The click before this one may have just opened the window it is on.
        session.recorder?.follow(session.captureScope(), windows: session.onScreenWindows().map(\.frame))
        session.recorder?.mark(make(local))
        session.onAgentPoint?(point)
    }

    func screenshot(closeUp: Bool = false) async -> [String: Any] {
        if let hub = session.deviceHub, hub.window == nil { return hub.refusal.reply }
        do {
            if closeUp {
                let scale = CGDisplayCopyDisplayMode(displayID).map { CGFloat($0.pixelWidth) / CGFloat(max(1, $0.width)) } ?? 2
                let windows = session.onScreenWindows().map { $0.frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY) }
                guard let shot = GUIRecordingShot.closeUp(
                    display: CGSize(width: bounds.width * scale, height: bounds.height * scale), scale: scale, windows: windows)
                else { return GUISandbox.failure(.noApp, "No window of this session's apps is on the display.") }
                let png = try await VirtualDisplayCapture.png(
                    of: displayID, scope: session.captureScope(), part: shot.part, size: shot.size)
                return [
                    "ok": true, "png_base64": png.base64EncodedString(),
                    "width": Int(shot.size.width), "height": Int(shot.size.height),
                    "message": "A close-up, only for looking: its pixels aren't the ones gui_click and gui_scroll take. Use refs, or a normal screenshot.",
                ]
            }
            let png = try await VirtualDisplayCapture.png(of: displayID, scope: session.captureScope())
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
        session.askForTrees()
        let roots = session.runningPIDs()
            // The app in use first: a big one before it could use up the element budget.
            .sorted { ($0 == session.lastPID ? 0 : 1, $0) < ($1 == session.lastPID ? 0 : 1, $1) }
            .flatMap { pid -> [GUIAXTree.Root] in
                if let hub = session.deviceHub, hub.pid == pid { return hub.treeRoots() }
                return AXElement.application(pid).windows.map { .init(node: $0, clip: bounds) }
            }
        let result = GUIAXTree.build(
            roots: roots, display: bounds, query: query, maxNodes: maxNodes, refsGiven: session.refsGiven)
        session.refs = result.refs
        session.refsGiven += result.refs.count
        var text = result.lines.isEmpty ? "(no elements on the GUI Sandbox\(query.map { " matching \"\($0)\"" } ?? ""))" : result.text
        if session.deviceHub?.isReady == false { text += "\n\(DeviceHubWindow.unreadable)" }
        return [
            "ok": true, "tree": text, "count": result.refs.count, "truncated": result.truncated,
            "message": "\(result.refs.count) element(s)\(result.truncated ? ", truncated" : "").",
        ]
    }

    /// The simulator's window when `pid` is Device Hub, which takes none of the usual input.
    private func hub(_ pid: pid_t) -> DeviceHubWindow? { session.deviceHub.flatMap { $0.pid == pid ? $0 : nil } }

    private func pressed(_ hub: DeviceHubWindow, at point: CGPoint, _ what: String) -> [String: Any] {
        mark(point) { .click($0) }
        session.lastPID = hub.pid
        return ["ok": true, "message": "Pressed \(what)."]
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
            if let hub = hub(node.pid) {
                guard let element = node as? AXElement, hub.owns(element) else { return hub.refusal.reply }
                let frame = node.frame  // Pressing it can make it go away.
                guard button == .left, clicks == 1, element.actions.contains(kAXPressAction as String),
                      element.perform(kAXPressAction as String) else { return DeviceHubWindow.noControl.reply }
                return pressed(hub, at: CGPoint(x: frame.midX, y: frame.midY), ref)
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
            switch GUIGuards.owner(at: point, windows: session.onScreenWindows().map { ($0.pid, $0.frame) }, allows: allows) {
            case .failure(let refusal): return refusal.reply
            case .success(let value): pid = value
            }
        }
        if let hub = hub(pid) {
            guard hub.window != nil else { return hub.refusal.reply }
            guard button == .left, clicks == 1, hub.press(at: point) else { return DeviceHubWindow.noControl.reply }
            return pressed(hub, at: point, "the control at (\(params["x"] ?? "?"), \(params["y"] ?? "?"))")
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

    private func type(_ text: String, into ref: AXElement?, submit: Bool, hub: DeviceHubWindow) async -> [String: Any] {
        guard hub.window != nil else { return hub.refusal.reply }
        let field = ref ?? hub.focusedField()
        if let refusal = GUIGuards.focusRefusal(field, verifiedRef: false) { return refusal.reply }
        guard let field, field.takesText, hub.owns(field) else {
            return GUISandbox.failure(.badArgs, "That isn't a text field; on the simulator, text goes into one gui_tree lists.")
        }
        // Focus moves to a field when it is pressed, so before its text is set.
        let focused = submit ? await hub.focus(field) : false
        // The user may have taken over, or the simulator gone, while it was waiting.
        var isStillOurs: Bool { !session.paused && session.deviceHub?.id == hub.id }
        guard isStillOurs else { return GUISandbox.failure(.paused, "The user has taken the app over.") }
        guard await hub.fill(field, with: text, replacing: ref?.isSingleLineField == true) else {
            return GUISandbox.failure(.badArgs, "That field didn't take the text.")
        }
        // Whatever has the keyboard by now, Return is only meant for this field.
        let ours = isStillOurs
        let sent = focused && posts && ours && field.isFocused && GUIInput.keyCode("return").map { hub.key($0, shift: false) } == true
        session.recorder?.mark(.typed(text, submit: sent))
        if ours { session.lastPID = hub.pid }
        return ["ok": true, "message": "Filled in \(text.count) character(s)\(!submit ? "" : sent ? " and pressed Return" : ", but couldn't press Return; press the button that submits it").\(sent ? "" : " Some SwiftUI fields show text set this way without telling their app: if the button that needs it stays disabled, press the field, gui_type all but the last character and gui_press that one.")"]
    }

    func type(_ params: [String: Any]) async -> [String: Any] {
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
            if let hub = hub(node.pid) {
                guard let element = node as? AXElement else { return hub.refusal.reply }
                return await type(text, into: element, submit: params["submit"] as? Bool == true, hub: hub)
            }
            (node as? AXElement)?.focus()
            named = node as? AXElement
            if node.isSingleLineField { replacing = node as? AXElement }
            pid = node.pid
        } else {
            guard let last = session.keyPID else {
                return GUISandbox.failure(.noApp, "No app to type into.")
            }
            pid = last
        }
        guard session.allows(pid) else {
            return GUISandbox.failure(.notAllowed, "The app to type into isn't one this session launched.")
        }
        if let hub = hub(pid) { return await type(text, into: nil, submit: params["submit"] as? Bool == true, hub: hub) }
        // Whatever has focus now (a ref's focus can move elsewhere) must not be secure.
        var focused = AXElement.application(pid).focusedElement
        // A web page moves its focus a moment after it is asked to.
        for _ in 0..<5 {
            guard posts, let named, GUIGuards.isElsewhere(focused, named: named) else { break }
            try? await Task.sleep(for: .milliseconds(100))
            guard !session.paused, session.allows(pid) else { return GUISandbox.failure(.paused, "The user has taken the app over.") }
            focused = AXElement.application(pid).focusedElement
        }
        if let refusal = GUIGuards.focusRefusal(focused, verifiedRef: params["ref"] is String) {
            return refusal.reply
        }
        if posts, let named, GUIGuards.isElsewhere(focused, named: named) {
            return GUISandbox.failure(.badArgs, "Another text field kept the keyboard, so nothing was typed. Click the field first, then type without a ref.")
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
        guard let pid = session.keyPID else {
            return GUISandbox.failure(.noApp, "No app to send keys to.")
        }
        guard session.allows(pid) else {
            return GUISandbox.failure(.notAllowed, "The app to send keys to isn't one this session launched.")
        }
        // Shortcuts with cmd or control never insert text; anything else might land in a
        // password field, so it needs a readable, non-secure focus.
        let hub = hub(pid)
        if let hub {
            guard hub.window != nil else { return hub.refusal.reply }
            // A shortcut is Device Hub's own: ⌘Q would shut down every simulator.
            guard flags.subtracting(.maskShift).isEmpty else {
                return GUISandbox.failure(.badArgs, "Only shift works with a key on the simulator: Device Hub takes other shortcuts for itself.")
            }
        }
        let shortcut = flags.contains(.maskCommand) || flags.contains(.maskControl)
        if !GUIGuards.navigationKeys.contains(key.lowercased()), !shortcut,
           let refusal = GUIGuards.focusRefusal(hub != nil ? hub?.focusedField() : AXElement.application(pid).focusedElement, verifiedRef: false) {
            return refusal.reply
        }
        guard posts else { return GUISandbox.inputFailure() }
        if let hub {
            guard !hub.isFrontmost else {
                return GUISandbox.failure(.badArgs, "The user is in Device Hub right now, so a key could go to another window; try again in a moment.")
            }
            guard hub.key(code, shift: flags.contains(.maskShift)) else { return hub.refusal.reply }
        } else {
            GUIInput.press(code, flags: flags, pid: pid)
        }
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
        switch GUIGuards.owner(at: point, windows: session.onScreenWindows().map { ($0.pid, $0.frame) }, allows: allows) {
        case .failure(let refusal): return refusal.reply
        case .success(let value): pid = value
        }
        let dx = (params["dx"] as? NSNumber)?.intValue ?? 0
        let dy = (params["dy"] as? NSNumber)?.intValue ?? 0
        if let hub = hub(pid) {
            guard hub.window != nil else { return hub.refusal.reply }
            guard let way = hub.scroll(at: point, dx: dx, dy: dy) else {
                return GUISandbox.failure(.badArgs, "Nothing gui_tree lists there scrolls that way.")
            }
            mark(point) { .scroll($0) }
            session.lastPID = pid
            return ["ok": true, "message": "Scrolled one page \(way); the simulator only scrolls by pages."]
        }
        guard posts else { return GUISandbox.inputFailure() }
        GUIInput.scroll(at: point, pid: pid, dx: dx, dy: dy)
        mark(point) { .scroll($0) }
        session.lastPID = pid
        return ["ok": true, "message": "Scrolled by (\(dx), \(dy))."]
    }
}
