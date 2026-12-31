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

    /// Whether the keyboard is known to be in the field the agent named.
    @MainActor
    static func isIn(_ focused: GUIAXNode?, named: GUIAXNode) -> Bool {
        named.isFocused || focused.map { $0.takesText && !isElsewhere($0, named: named) } == true
    }

    /// Whether pressing `element` selected it beside `old`, instead of in its place.
    static func added(_ element: AXElement, to old: AXElement, in selected: [AXElement]) -> Bool {
        let has = { (one: AXElement) in selected.contains { CFEqual($0.element, one.element) } }
        return has(element) && has(old)
    }

    /// Whether a field that reads `value` holds the `typed` text. Fields tidy up what is typed:
    /// curly quotes, a capital, a dash.
    static func holds(_ value: String, typed: String) -> Bool {
        func plain(_ text: String) -> String {
            var text = text.lowercased()
            for (fancy, simple) in [("’", "'"), ("‘", "'"), ("“", "\""), ("”", "\""), ("—", "--"), ("…", "...")] {
                text = text.replacingOccurrences(of: fancy, with: simple)
            }
            return text.filter { !$0.isWhitespace }
        }
        return plain(value).contains(plain(typed))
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

/// Lends a clipboard to a paste, and gives it back with what was on it.
@MainActor
final class GUIClipboard {
    /// What clipboard managers look for, to leave something out of their history (nspasteboard.org).
    private static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private let pasteboard: NSPasteboard
    private let items: [NSPasteboardItem]
    private var change = 0
    private var quitting: NSObjectProtocol?

    /// Nil when what is on the clipboard can't be read, and so couldn't be given back.
    init?(_ pasteboard: NSPasteboard) {
        self.pasteboard = pasteboard
        var items: [NSPasteboardItem] = []
        for item in pasteboard.pasteboardItems ?? [] {
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            if copy.types.isEmpty, !item.types.isEmpty { return nil }
            items.append(copy)
        }
        self.items = items
        change = pasteboard.changeCount
    }

    func lend(_ files: [NSURL]) -> Bool {
        pasteboard.clearContents()
        let wrote = pasteboard.writeObjects(files)
        pasteboard.setData(Data(), forType: Self.transient)
        change = pasteboard.changeCount
        quitting = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in MainActor.assumeIsolated { self?.giveBack() } }
        return wrote
    }

    /// Unless the user has copied something since: that is theirs already.
    func giveBack() {
        if let quitting { NotificationCenter.default.removeObserver(quitting) }
        quitting = nil
        guard pasteboard.changeCount == change else { return }
        pasteboard.clearContents()
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }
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

    /// Whether the agent may still act after a wait: the user hasn't used the app meanwhile.
    private func isOurs(_ pid: pid_t) -> Bool {
        !session.paused && !session.userDriving && !session.needsLook && session.allows(pid)
    }

    /// For an action that hasn't done anything yet: the host says that nothing was done.
    private static var usersNow: [String: Any] { GUISandbox.failure(.paused, "The user is using the app.") }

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

    /// The element, once it is known to be one this session may act on.
    private func element(for ref: String) -> Result<AXElement, GUIRefusal> {
        switch GUIGuards.node(for: ref, refs: session.refs, allows: allows) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let node):
            guard let element = node as? AXElement else { return .failure(.init(.staleRef, "\(ref) is gone from the app.")) }
            if let hub = hub(node.pid), !hub.owns(element) { return .failure(hub.refusal) }
            return .success(element)
        }
    }

    /// Run one of the app's own actions on an element, as `tree` lists them.
    func perform(_ params: [String: Any]) -> [String: Any] {
        guard let ref = params["ref"] as? String, let name = params["name"] as? String else {
            return GUISandbox.failure(.badArgs, "Give the ref and the action's name.")
        }
        let element: AXElement
        switch self.element(for: ref) {
        case .failure(let refusal): return refusal.reply
        case .success(let value): element = value
        }
        let actions = element.actions
        guard let action = AXElement.action(named: name, in: actions) else {
            let own = actions.compactMap(AXElement.ownName)
            return GUISandbox.failure(.badArgs, "\(ref) has no action \"\(name)\"; " + (own.isEmpty ? "it has none of its own." : "it has: \(own.joined(separator: ", "))."))
        }
        let frame = element.frame  // The action can make it go away.
        guard element.perform(action) else { return GUISandbox.failure(.badArgs, "\(ref) didn't take the action \"\(name)\".") }
        if !frame.isNull { mark(CGPoint(x: frame.midX, y: frame.midY)) { .click($0) } }
        session.lastPID = element.pid
        return ["ok": true, "message": "Did \"\(AXElement.ownName(action) ?? name)\" on \(ref)."]
    }

    /// Open the context menu at `point`. Some apps (Messages) ignore a posted right click while in
    /// the background but open the menu when asked through Accessibility; others only know the click.
    private func openMenu(at point: CGPoint, pid: pid_t, of element: AXElement?, what: String) async -> [String: Any] {
        let before = Set(GUIWindow.onScreen(of: pid).map(\.id))
        func opened() async -> Bool {
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(100))
                if GUIWindow.onScreen(of: pid).contains(where: { !before.contains($0.id) }) { return true }
            }
            return false
        }
        func ask() -> Bool {
            if let element, element.actions.contains(kAXShowMenuAction as String) { return element.perform(kAXShowMenuAction as String) }
            return AXElement.showMenu(at: point, pid: pid)
        }
        func click() -> Bool {
            if posts { GUIInput.click(at: point, pid: pid, button: .right) }
            return posts
        }
        // A web page can draw its own menu, with no window to tell by, so it is asked once only.
        // Else a ref names what the menu is for, and at a point that is for the app to say.
        let isWeb = (element ?? AXElement.hit(at: point, pid: pid))?.isInWebPage == true
        let ways = isWeb ? [posts ? click : ask] : element != nil ? [ask, click] : [click, ask]
        mark(point) { .click($0) }
        session.lastPID = pid
        var tried = false
        for way in ways {
            guard isOurs(pid) else {
                return tried ? ["ok": true, "message": "Right-clicked \(what), and then the user began to use the app. Look again before you act."] : Self.usersNow
            }
            guard way() else { continue }
            tried = true
            if await opened() { return ["ok": true, "message": "Right-clicked \(what), and a menu opened: gui_tree lists it."] }
        }
        guard tried else { return GUISandbox.inputFailure() }
        return ["ok": true, "message": "Right-clicked \(what), but no menu window opened. Look with gui_screenshot, since the app may draw its own. If gui_tree lists actions for the element, use gui_click with its ref and action."]
    }

    /// Press an element as a click would, and leave only it selected. In a Catalyst list where
    /// several rows can be selected (Messages' conversations) a press adds the row to those that
    /// are, so nothing opens, and a Delete would take them all.
    /// Returns what else to tell the agent, or nil when the press failed.
    private func press(_ element: AXElement) async -> String? {
        let list = element.isCatalyst ? element.parent : nil
        let before = list?.selectedChildren ?? []
        guard element.perform(kAXPressAction as String) else { return nil }
        // More than one is somebody selecting several.
        guard let list, before.count == 1, let old = before.first, !CFEqual(old.element, element.element) else { return "" }
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(100))
            guard isOurs(element.pid) else { return " Then the user began to use the app. Look again before you act." }
            let now = list.selectedChildren
            if now.count == 1, CFEqual(now[0].element, element.element) { return "" }
            guard GUIGuards.added(element, to: old, in: now) else { continue }
            return old.perform(kAXPressAction as String)
                ? " That selected it beside the row that was selected, so that one was deselected."
                : " It is now selected beside the row that was: check before you act on the selection."
        }
        return " Check with gui_screenshot that it did what you meant: the selection beside it didn't change as expected."
    }

    func click(_ params: [String: Any]) async -> [String: Any] {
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
            let frame = node.frame  // Pressing it can make it go away.
            if button == .left, clicks == 1, let element = node as? AXElement,
               element.actions.contains(kAXPressAction as String), let also = await press(element) {
                if !frame.isNull { mark(CGPoint(x: frame.midX, y: frame.midY)) { .click($0) } }
                session.lastPID = node.pid
                return ["ok": true, "message": "Pressed \(ref).\(also)"]
            }
            if !posts, button != .right {
                guard button == .left, clicks == 1, node.takesText, (node as? AXElement)?.focus() == true else {
                    return GUISandbox.inputFailure()
                }
                session.lastPID = node.pid
                return ["ok": true, "message": "Focused \(ref)."]
            }
            guard !frame.isNull, VirtualDisplayGeometry.overlaps(frame, bounds) else {
                return GUISandbox.failure(.staleRef, "\(ref) isn't on the GUI Sandbox display.")
            }
            if button == .right, clicks == 1 {
                let point = VirtualDisplayGeometry.clamp(CGPoint(x: frame.midX, y: frame.midY), to: bounds.intersection(frame))
                return await openMenu(at: point, pid: node.pid, of: node as? AXElement, what: ref)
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
        if button == .right, clicks == 1 {
            return await openMenu(at: point, pid: pid, of: nil, what: "(\(params["x"] ?? "?"), \(params["y"] ?? "?"))")
        }
        var did = "Clicked", also = ""
        if posts {
            // In the background a Catalyst app ignores a posted click, so press what is there.
            // Text that has the keyboard is left to the click, which places the caret.
            let isCatalyst = AXElement.application(pid).isCatalyst
            if isCatalyst, button == .left, clicks == 1, let control = AXElement.control(at: point, pid: pid), !(control.takesText && control.isFocused),
               let pressed = await press(control) {
                did = "Pressed the control at"
                also = pressed
            } else {
                guard isOurs(pid) else { return Self.usersNow }
                GUIInput.click(at: point, pid: pid, button: button, clicks: clicks)
                if isCatalyst { also = " This app may ignore a click there while in the background: check with gui_screenshot." }
            }
        } else {
            guard button == .left, clicks == 1, let control = AXElement.control(at: point, pid: pid) else {
                return GUISandbox.inputFailure()
            }
            if control.takesText, !control.isCatalyst {
                guard control.pressOrFocus() else { return GUISandbox.inputFailure() }
                did = "Focused the field at"
            } else {
                guard let pressed = await press(control) else { return GUISandbox.inputFailure() }
                did = "Pressed the control at"
                also = pressed
            }
        }
        mark(point) { .click($0) }
        session.lastPID = pid
        let what = params["ref"] as? String ?? "(\(params["x"] ?? "?"), \(params["y"] ?? "?"))"
        return ["ok": true, "message": "\(did) \(what)\(clicks > 1 ? " \(clicks)x" : "").\(also)"]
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

    /// What has the keyboard in `pid`. An app busy with the last key can take a moment to say.
    private func focusedElement(of pid: pid_t) async -> AXElement? {
        for _ in 0..<4 {
            if let focused = AXElement.application(pid).focusedElement { return focused }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return AXElement.application(pid).focusedElement
    }

    /// Give `field` the keyboard; what has it in the end. Catalyst apps (Messages) accept being
    /// asked for focus and do nothing, so the field is pressed if it doesn't get it.
    private func focus(_ field: AXElement) async -> Result<AXElement?, GUIRefusal> {
        field.focus()
        var focused = await focusedElement(of: field.pid)
        guard posts else { return .success(focused) }
        for attempt in 0..<10 where !GUIGuards.isIn(focused, named: field) {
            // Only a text field: pressing anything else does what it is for.
            if attempt == 4, field.takesText {
                let frame = field.frame
                if field.actions.contains(kAXPressAction as String) {
                    _ = field.perform(kAXPressAction as String)
                } else if !frame.isNull, VirtualDisplayGeometry.overlaps(frame, bounds) {
                    let point = VirtualDisplayGeometry.clamp(CGPoint(x: frame.midX, y: frame.midY), to: bounds.intersection(frame))
                    GUIInput.click(at: point, pid: field.pid)
                }
            }
            // A web page moves its focus a moment after it is asked to.
            try? await Task.sleep(for: .milliseconds(100))
            guard isOurs(field.pid) else { return .failure(.init(.paused, "The user is using the app.")) }
            focused = AXElement.application(field.pid).focusedElement
        }
        if GUIGuards.isElsewhere(focused, named: field) {
            return .failure(.init(.badArgs, "Another text field kept the keyboard, so nothing was typed. Click the field first, then type without a ref."))
        }
        return .success(focused)
    }

    /// Whether `field` shows `text` once the app has caught up; nil when it doesn't say what it
    /// holds, or holds too much to go through.
    private func shows(_ text: String, in field: AXElement) async -> Bool? {
        let deadline = Date(timeIntervalSinceNow: 1.2)
        var says = false
        repeat {
            // An empty field in a Catalyst app gives none, so one may still come.
            if let value = field.readableValue {
                guard value.utf16.count < 200_000 else { return nil }
                if GUIGuards.holds(value, typed: text) { return true }
                says = true
            }
            try? await Task.sleep(for: .milliseconds(100))
        } while Date() < deadline
        return says ? false : nil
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
        let focused: AXElement?
        if let named {
            switch await focus(named) {
            case .failure(let refusal): return refusal.reply
            case .success(let value): focused = value
            }
        } else {
            focused = await focusedElement(of: pid)
        }
        guard isOurs(pid) else { return Self.usersNow }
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
        session.lastPID = pid
        let field = named ?? focused.flatMap { $0.takesText ? $0 : nil }
        let shown = if let field, !text.isEmpty { await shows(text, in: field) } else { Bool?.none }
        guard isOurs(pid) else {
            // Not a refusal: told that nothing was done, the agent would type it again.
            session.recorder?.mark(.typed(text, submit: false))
            return ["ok": true, "message": "Typed \(text.count) character(s), and then the user began to use the app\(submit ? ", so Return was not pressed" : ""). Look again before you act."]
        }
        // Return can send a message, and there is no taking back half of one.
        let submitted = submit && shown != false
        if submitted, let code = GUIInput.keyCode("return") { GUIInput.press(code, pid: pid) }
        session.recorder?.mark(.typed(text, submit: submitted))
        var message = "Typed \(text.count) character(s)\(submitted ? " and pressed Return" : "")."
        if shown == false {
            message += " But the field doesn't show all of that text\(submit ? ", so Return was not pressed" : ""): look at it with gui_tree or gui_screenshot, and correct it before you go on. If it is all there after all, press Return with gui_press."
        } else if shown == nil, field != nil, !text.isEmpty {
            message += " The field doesn't say what it holds, so check with gui_screenshot that the text is there."
        }
        return ["ok": true, "message": message]
    }

    /// Which session is pasting: they share the user's one clipboard.
    private static var isPasting = false
    /// How long an app has to read pasted files before the clipboard is the user's again.
    private static let pasteTime: Duration = .seconds(2)

    /// Paste files into a field, leaving the user's clipboard as it was.
    func paste(_ params: [String: Any]) async -> [String: Any] {
        guard let paths = params["paths"] as? [String], !paths.isEmpty else {
            return GUISandbox.failure(.badArgs, "Give the paths of the files to paste.")
        }
        var files: [NSURL] = []
        for path in paths {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, relativeTo: URL(fileURLWithPath: session.directory, isDirectory: true))
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                return GUISandbox.failure(.badArgs, "There is no readable file at \(path).")
            }
            files.append(url.absoluteURL as NSURL)
        }
        guard posts, let key = GUIInput.keyCode("v") else { return GUISandbox.inputFailure() }
        // Before looking at what has the keyboard, which can change while another session pastes.
        while Self.isPasting { try? await Task.sleep(for: .milliseconds(100)) }
        Self.isPasting = true
        defer { Self.isPasting = false }
        let pid: pid_t, focused: AXElement?
        if let ref = params["ref"] as? String {
            let field: AXElement
            switch element(for: ref) {
            case .failure(let refusal): return refusal.reply
            case .success(let value): field = value
            }
            if let refusal = GUIGuards.typingRefusal(field) { return refusal.reply }
            pid = field.pid
            guard hub(pid) == nil else { return Self.noPasting }
            switch await focus(field) {
            case .failure(let refusal): return refusal.reply
            case .success(let value): focused = value
            }
        } else {
            guard let last = session.keyPID else { return GUISandbox.failure(.noApp, "No app to paste into.") }
            pid = last
            guard hub(pid) == nil else { return Self.noPasting }
            focused = await focusedElement(of: pid)
        }
        if let refusal = GUIGuards.focusRefusal(focused, verifiedRef: params["ref"] is String) { return refusal.reply }
        guard isOurs(pid) else { return Self.usersNow }
        guard let clipboard = GUIClipboard(.general) else {
            return GUISandbox.failure(.badArgs, "What the user has on the clipboard can't be read, so it couldn't be put back; nothing was pasted.")
        }
        guard clipboard.lend(files) else {
            clipboard.giveBack()
            return GUISandbox.failure(.badArgs, "Couldn't put the files on the clipboard.")
        }
        GUIInput.press(key, flags: .maskCommand, pid: pid)
        session.recorder?.mark(.pressed("v", modifiers: ["cmd"]))
        session.lastPID = pid
        try? await Task.sleep(for: Self.pasteTime)
        clipboard.giveBack()
        return ["ok": true, "message": "Pasted \(files.count) file(s), and put the user's clipboard back. Check with gui_screenshot that the app took them."]
    }

    private static var noPasting: [String: Any] {
        GUISandbox.failure(.badArgs, "Files can't be pasted into the simulator; `xcrun simctl addmedia` adds photos to it.")
    }

    func press(_ params: [String: Any]) async -> [String: Any] {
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
        if !GUIGuards.navigationKeys.contains(key.lowercased()), !shortcut {
            let focused = if let hub { hub.focusedField() } else { await focusedElement(of: pid) }
            if let refusal = GUIGuards.focusRefusal(focused, verifiedRef: false) { return refusal.reply }
            guard isOurs(pid) else { return Self.usersNow }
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
