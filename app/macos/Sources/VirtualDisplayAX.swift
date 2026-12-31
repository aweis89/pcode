import AppKit
import ApplicationServices

/// One accessibility element, as the tree builder reads it. `AXElement` is the live
/// one; tests build fakes.
protocol GUIAXNode: AnyObject {
    var pid: pid_t { get }
    var role: String { get }
    var subrole: String { get }
    var title: String { get }
    var label: String { get }
    var value: String { get }
    /// Global display space; `.null` when the element has no position.
    var frame: CGRect { get }
    var isEnabled: Bool { get }
    var isFocused: Bool { get }
    var children: [GUIAXNode] { get }
    /// Whether the element still exists in its app.
    var isAlive: Bool { get }
    /// What the app itself offers to do with the element, such as a message's "Reply…".
    var ownActions: [String] { get }
}

extension GUIAXNode {
    var ownActions: [String] { [] }
    var isSecure: Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    /// Holds one value (an address, a name), so typing into it by ref replaces that value. A
    /// text area keeps its text: that is a document.
    var isSingleLineField: Bool { role == "AXTextField" || role == "AXComboBox" }
    var takesText: Bool { isSingleLineField || role == "AXTextArea" }
}

/// A node with each thing about it asked for once: to the app that is a question every time,
/// and a line of the tree needs some of them four times over.
private final class ReadOnce: GUIAXNode {
    let node: GUIAXNode
    init(_ node: GUIAXNode) { self.node = node }
    var pid: pid_t { node.pid }
    lazy var role = node.role
    lazy var subrole = node.subrole
    lazy var title = node.title
    lazy var label = node.label
    lazy var value = isSecure ? "" : node.value
    lazy var frame = node.frame
    lazy var isEnabled = node.isEnabled
    lazy var isFocused = node.isFocused
    lazy var children = node.children
    lazy var ownActions = node.ownActions
    var isAlive: Bool { node.isAlive }
}

/// A compact, bounded text tree of the sandboxed apps' windows, with `@gN` refs.
struct GUIAXTree {
    struct Result {
        var lines: [String]
        var refs: [String: GUIAXNode]
        var truncated: Bool
        var text: String { lines.joined(separator: "\n") }
    }

    /// Containers that add nothing on their own: shown only if titled, always descended.
    static let structural: Set<String> = [
        "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXLayoutItem",
        "AXUnknown", "AXSplitter", "AXMatte", "AXGrowArea",
    ]
    static let maxDepth = 40
    /// AX round trips are slow; stop walking after this many elements whatever is found.
    static let visitBudget = 1500
    static let maxText = 80
    static let maxActions = 12

    /// Where to start walking, and the part of the display its elements can be seen in.
    struct Root {
        let node: GUIAXNode
        let clip: CGRect
    }

    static func build(
        windows: [GUIAXNode], display: CGRect, query: String?, maxNodes: Int
    ) -> Result {
        build(roots: windows.map { Root(node: $0, clip: display) }, display: display, query: query, maxNodes: maxNodes)
    }

    /// Refs are numbered from after `refsGiven`. Stops after `time`, since a stalled app takes
    /// a quarter of a second for every answer it doesn't give.
    static func build(
        roots: [Root], display: CGRect, query: String?, maxNodes: Int, refsGiven: Int = 0, within time: TimeInterval = 3
    ) -> Result {
        let deadline = Date(timeIntervalSinceNow: time)
        let limit = max(1, min(maxNodes, 400))
        let needle = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        var result = Result(lines: [], refs: [:], truncated: false)
        var visited = 0, isLate = false

        // `offered`: the actions of the listed element this is in, which needn't be repeated.
        func visit(_ live: GUIAXNode, clip: CGRect, depth: Int, offered: [String]) {
            guard !result.truncated else { return }
            let node = ReadOnce(live)
            visited += 1
            isLate = deadline < .now
            if visited > visitBudget || depth > maxDepth || isLate {
                result.truncated = true
                return
            }
            let frame = node.frame
            // Out of sight: neither it nor (in practice) its children are visible.
            if !frame.isNull, !frame.isEmpty, !VirtualDisplayGeometry.overlaps(frame, clip) { return }
            // A submenu that isn't open. It has a place once it is.
            if node.role == "AXMenu", frame.isNull || frame.isEmpty { return }
            let shown = show(node, needle: needle)
            if shown {
                if result.refs.count >= limit {
                    result.truncated = true
                    return
                }
                let ref = "@g\(refsGiven + result.refs.count + 1)"
                result.refs[ref] = live
                let indent = needle.isEmpty ? String(repeating: "  ", count: min(depth, 12)) : ""
                result.lines.append(indent + line(ref: ref, node: node, display: display, offered: offered))
            }
            let offered = shown && !node.ownActions.isEmpty ? node.ownActions : offered
            for child in node.children { visit(child, clip: clip, depth: depth + (shown ? 1 : 0), offered: offered) }
        }

        for root in roots { visit(root.node, clip: root.clip.intersection(display), depth: 0, offered: []) }
        if result.truncated {
            result.lines.append(isLate
                ? "… stopped at \(result.refs.count) elements: the app is answering slowly. Try again in a moment."
                : "… truncated at \(result.refs.count) elements; narrow with query.")
        }
        return result
    }

    private static func show(_ node: GUIAXNode, needle: String) -> Bool {
        let named = !node.title.isEmpty || !node.label.isEmpty
        if structural.contains(node.role) && !named { return false }
        if node.role.isEmpty { return false }
        guard !needle.isEmpty else { return true }
        let haystack = [node.role, node.title, node.label, node.isSecure ? "" : node.value]
        return haystack.contains { $0.lowercased().contains(needle) }
    }

    static func line(ref: String, node: GUIAXNode, display: CGRect, offered: [String] = []) -> String {
        var parts = [ref, node.role]
        if !node.title.isEmpty { parts.append(quoted(node.title)) }
        if !node.label.isEmpty, node.label != node.title { parts.append("label=" + quoted(node.label)) }
        if node.isSecure {
            parts.append("value=[REDACTED]")
        } else if !node.value.isEmpty, node.value != node.title {
            parts.append("value=" + quoted(node.value))
        }
        if !node.frame.isNull, !node.frame.isEmpty {
            let r = VirtualDisplayGeometry.agentRect(fromGlobal: node.frame, display: display)
            parts.append("[\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))]")
        }
        if !node.isEnabled { parts.append("disabled") }
        if node.isFocused { parts.append("focused") }
        if !node.ownActions.isEmpty, node.ownActions != offered {
            parts.append("actions=" + node.ownActions.prefix(maxActions).map(quoted).joined(separator: ","))
        }
        return parts.joined(separator: " ")
    }

    private static func quoted(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        let cut = flat.count > maxText ? String(flat.prefix(maxText)) + "…" : flat
        return "\"" + cut.replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// A live `AXUIElement`. Reads are synchronous IPC with a short timeout, so a hung app
/// can't stall the main thread for long.
final class AXElement: GUIAXNode {
    let element: AXUIElement
    let pid: pid_t

    init(_ element: AXUIElement, pid: pid_t) {
        self.element = element
        self.pid = pid
        AXUIElementSetMessagingTimeout(element, 0.25)
    }

    static func application(_ pid: pid_t) -> AXElement {
        AXElement(AXUIElementCreateApplication(pid), pid: pid)
    }

    func attribute(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func string(_ name: String) -> String {
        guard let value = attribute(name) else { return "" }
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    private func bool(_ name: String) -> Bool? { (attribute(name) as? NSNumber)?.boolValue }

    var role: String { string(kAXRoleAttribute) }
    var subrole: String { string(kAXSubroleAttribute) }
    var title: String { string(kAXTitleAttribute) }
    var label: String { string(kAXDescriptionAttribute) }
    // Never read a secure field's value, even to throw it away.
    var value: String { isSecure ? "" : string(kAXValueAttribute) }
    /// The value, or nil when the app doesn't give one: an empty field gives "".
    var readableValue: String? { isSecure ? nil : attribute(kAXValueAttribute) as? String }
    var isEnabled: Bool { bool(kAXEnabledAttribute) ?? true }
    var isFocused: Bool { bool(kAXFocusedAttribute) ?? false }

    var position: CGPoint? {
        guard let value = attribute(kAXPositionAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
    }

    var size: CGSize? {
        guard let value = attribute(kAXSizeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
    }

    var frame: CGRect {
        guard let position, let size else { return .null }
        return CGRect(origin: position, size: size)
    }

    var children: [GUIAXNode] { elements(kAXChildrenAttribute) }
    /// An app's windows. macOS leaves out those on a Space that isn't showing, such as the
    /// desktop while the user is in a full-screen app; the main one, which a new window is,
    /// can still be had.
    var windows: [AXElement] {
        let listed = elements(kAXWindowsAttribute)
        guard let main = mainWindow, !listed.contains(where: { CFEqual($0.element, main.element) }) else { return listed }
        return listed + [main]
    }
    var focusedElement: AXElement? {
        guard let value = attribute(kAXFocusedUIElementAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return AXElement(element, pid: pid)
    }

    var mainWindow: AXElement? {
        guard let value = attribute(kAXMainWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return AXElement(value as! AXUIElement, pid: pid)
    }
    func makeMain() { AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue) }

    var isFullScreen: Bool { bool("AXFullScreen") ?? false }
    func leaveFullScreen() { AXUIElementSetAttributeValue(element, "AXFullScreen" as CFString, kCFBooleanFalse) }
    var isMinimized: Bool { bool(kAXMinimizedAttribute) ?? false }
    func restore() { AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }

    var identifier: String { string(kAXIdentifierAttribute) }
    var placeholder: String { string(kAXPlaceholderValueAttribute) }

    private typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindow: GetWindow? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow")
        .map { unsafeBitCast($0, to: GetWindow.self) }

    /// The window server's number for the window this is, or is in. Undocumented.
    var windowID: CGWindowID? {
        var id: CGWindowID = 0
        guard Self.getWindow?(element, &id) == .success, id != 0 else { return nil }
        return id
    }

    /// Longest a walk may hold up the main thread; what it hasn't found by then isn't there.
    private static let walkTime: TimeInterval = 2

    /// Everything below this, in order and within `visitBudget`, not entering what `skipping` matches.
    func descendants(maxDepth: Int, limit: Int = GUIAXTree.visitBudget, skipping: (AXElement) -> Bool = { _ in false }) -> [AXElement] {
        var found: [AXElement] = []
        let deadline = Date(timeIntervalSinceNow: Self.walkTime)
        func visit(_ element: AXElement, _ depth: Int) {
            for child in element.elements(kAXChildrenAttribute) where found.count < limit && deadline > .now && !skipping(child) {
                found.append(child)
                if depth < maxDepth { visit(child, depth + 1) }
            }
        }
        visit(self, 1)
        return found
    }

    func firstDescendant(maxDepth: Int = GUIAXTree.maxDepth, where matches: (AXElement) -> Bool) -> AXElement? {
        var budget = GUIAXTree.visitBudget
        let deadline = Date(timeIntervalSinceNow: Self.walkTime)
        func visit(_ element: AXElement, _ depth: Int) -> AXElement? {
            for child in element.elements(kAXChildrenAttribute) where budget > 0 && deadline > .now {
                budget -= 1
                if matches(child) { return child }
                if depth < maxDepth, let found = visit(child, depth + 1) { return found }
            }
            return nil
        }
        return visit(self, 1)
    }

    /// Press this window's close button.
    func closeWindow() {
        guard let value = attribute(kAXCloseButtonAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return }
        _ = AXElement(value as! AXUIElement, pid: pid).perform(kAXPressAction as String)
    }

    private func elements(_ name: String) -> [AXElement] {
        guard let array = attribute(name) as? [AXUIElement] else { return [] }
        return array.map { AXElement($0, pid: pid) }
    }

    var isAlive: Bool {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
        return error != .invalidUIElement && error != .cannotComplete
    }

    /// Electron and Chromium build their accessibility tree only when asked. Whether this app
    /// needn't be asked again: one still starting doesn't answer yet.
    func askForTree() -> Bool {
        let reply = AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return reply != .cannotComplete && reply != .apiDisabled
    }

    @discardableResult
    func setFrame(_ frame: CGRect) -> Bool {
        var origin = frame.origin, size = frame.size
        guard let position = AXValueCreate(.cgPoint, &origin), let extent = AXValueCreate(.cgSize, &size) else { return false }
        // Size, then position, then size again: some apps clamp size to the old screen.
        AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, extent)
        let moved = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position) == .success
        AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, extent)
        return moved
    }

    /// Whether the app got the request. One that times out was still sent (a button whose
    /// alert is up doesn't answer), so it must never be repeated another way.
    private static func sent(_ error: AXError) -> Bool { error == .success || error == .cannotComplete }

    func perform(_ action: String) -> Bool {
        Self.sent(AXUIElementPerformAction(element, action as CFString))
    }

    var actions: [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    /// The app's own actions by what they are called. macOS names them
    /// `Name:Reply…\nTarget:0x0\nSelector:(null)`.
    static func ownName(_ action: String) -> String? {
        guard action.hasPrefix("Name:") else { return nil }
        let name = action.dropFirst("Name:".count).prefix { $0 != "\n" }
        return name.isEmpty ? nil : String(name)
    }

    var ownActions: [String] { actions.compactMap(Self.ownName) }

    /// The action of these that `name` means, whatever its case and with or without its "…".
    static func action(named name: String, in actions: [String]) -> String? {
        let plain = { (text: String) in
            text.trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "…."))).lowercased()
        }
        let own = actions.filter { ownName($0) != nil }
        return own.first { ownName($0) == name } ?? own.first { ownName($0).map(plain) == plain(name) }
    }

    @discardableResult
    func focus() -> Bool {
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    /// Select all of a field's text; false when the app doesn't let that be set.
    func selectAllText() -> Bool {
        var range = CFRange(location: 0, length: value.utf16.count)
        guard let selection = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, selection) == .success
    }

    var parent: AXElement? {
        guard let value = attribute(kAXParentAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return AXElement(value as! AXUIElement, pid: pid)
    }

    func setValue(_ text: String) -> Bool { set(kAXValueAttribute, to: text) }

    private func set(_ name: String, to text: String) -> Bool {
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success, settable.boolValue else { return false }
        return Self.sent(AXUIElementSetAttributeValue(element, name as CFString, text as CFString))
    }

    /// Put `text` in the field without any key presses: at the insertion point, or in place of
    /// what a single-line field holds.
    func fill(_ text: String, replacing: Bool) -> Bool {
        guard replacing else { return set(kAXSelectedTextAttribute, to: text) }
        return selectAllText() && set(kAXSelectedTextAttribute, to: text) || set(kAXValueAttribute, to: text)
    }

    /// What is at a global point of `pid`'s windows.
    static func hit(at point: CGPoint, pid: pid_t) -> AXElement? {
        var hit: AXUIElement?
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let hit else { return nil }
        return AXElement(hit, pid: pid)
    }

    /// The field or pressable control at a point: the hit is often its text or icon.
    static func control(at point: CGPoint, pid: pid_t) -> AXElement? {
        var current = hit(at: point, pid: pid)
        for _ in 0..<5 {
            guard let element = current, !["AXWindow", "AXWebArea", "AXScrollArea", "AXApplication"].contains(element.role) else { return nil }
            if element.takesText || element.actions.contains(kAXPressAction as String) { return element }
            current = element.parent
        }
        return nil
    }

    /// Press this, or give it the keyboard if that is what a click on it is for.
    func pressOrFocus() -> Bool {
        takesText && !isCatalyst ? focus() : perform(kAXPressAction as String)
    }

    var selectedChildren: [AXElement] { elements(kAXSelectedChildrenAttribute) }

    /// Whether this is an iPad app built for the Mac, which takes synthetic input differently.
    var isCatalyst: Bool {
        guard let url = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return false }
        return Bundle(url: url)?.object(forInfoDictionaryKey: "UIDeviceFamily") != nil
    }

    var isBackgroundCatalyst: Bool {
        isCatalyst && NSRunningApplication(processIdentifier: pid)?.isActive == false
    }

    enum CatalystContent { case content(CGRect), alert, frame }

    /// Whether this is in what a Catalyst app draws, and where all of that is, or in what AppKit
    /// puts around it. In a window, sheet or popover, UIKit draws in one group.
    var catalystContent: CatalystContent {
        var current = self
        let deadline = Date(timeIntervalSinceNow: 0.5)
        while deadline > .now, !["AXWindow", "AXSheet", "AXPopover"].contains(current.role), let parent = current.parent {
            if ["AXWindow", "AXSheet", "AXPopover"].contains(parent.role) {
                if current.role == "AXGroup" { return .content(current.frame) }
                return parent.role == "AXSheet" ? .alert : .frame
            }
            current = parent
        }
        return .content(.null)
    }

    var isInWebPage: Bool {
        var current: AXElement? = self
        let deadline = Date(timeIntervalSinceNow: 0.5)
        while let element = current, deadline > .now {
            let role = element.role
            if role == "AXWebArea" { return true }
            if role == "AXWindow" || role == "AXApplication" { return false }
            current = element.parent
        }
        return false
    }

    /// Open the menu of what is at a global point of `pid`'s windows, or of what that is in.
    static func showMenu(at point: CGPoint, pid: pid_t) -> Bool {
        var current = hit(at: point, pid: pid)
        for _ in 0..<5 {
            guard let element = current, element.role != "AXWindow", element.role != "AXApplication" else { return false }
            if element.actions.contains(kAXShowMenuAction as String) { return element.perform(kAXShowMenuAction as String) }
            current = element.parent
        }
        return false
    }

    /// The element at a global point, if any app's accessibility hierarchy has one there.
    static func element(at point: CGPoint) -> AXElement? {
        let system = AXUIElementCreateSystemWide()
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success, let hit else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(hit, &pid)
        return AXElement(hit, pid: pid)
    }
}

/// Moves the sandboxed apps' windows: onto the virtual display, or back to a real one.
enum GUIWindowMover {
    /// Put every one of `windows` that isn't fully on `display` onto it. Returns those.
    /// Beside the ones at `taken`, where there is room: another session's window in front would
    /// be out of this one's sight, but in the way of its simulator.
    @discardableResult
    static func gather(_ windows: [AXElement], onto display: CGRect, taken: [CGRect] = []) -> [AXElement] {
        var moved: [AXElement] = []
        for (index, window) in windows.enumerated() {
            let frame = window.frame
            guard !frame.isNull else { continue }
            // Only one arriving: one too tall to fit is put back every second, and mustn't wander.
            let arriving = !VirtualDisplayGeometry.overlaps(frame, display)
            let target = VirtualDisplayGeometry.placement(for: frame, on: display, index: index, taken: arriving ? taken : [])
            guard target != frame else { continue }
            window.setFrame(target)
            moved.append(window)
        }
        return moved
    }

    /// Bring every one of `windows` that touches `display` back: to its place in `homes`, or
    /// else onto the main display.
    static func rescue(_ windows: [AXElement], from display: CGRect?, homes: [CGWindowID: CGRect] = [:]) {
        guard let main = NSScreen.screens.first else { return }
        // Cocoa's main-screen visible frame, flipped into global display space.
        let height = main.frame.height
        let visible = main.visibleFrame
        let target = CGRect(x: visible.minX, y: height - visible.maxY, width: visible.width, height: visible.height)
        for (index, window) in windows.enumerated() {
            let frame = window.frame
            guard !frame.isNull else { continue }
            if let display, !VirtualDisplayGeometry.overlaps(frame, display) { continue }
            let home = window.windowID.flatMap { homes[$0] }
            window.setFrame(home ?? VirtualDisplayGeometry.placement(for: frame, on: target, index: index))
        }
    }
}
