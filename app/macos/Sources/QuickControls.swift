import AppKit

// Click by letter outside the transcript. Buttons drawn by SwiftUI are not views, and nearly
// two thousand of them could never all opt in, so this reads the tree the app already keeps for
// VoiceOver: whatever says it can be pressed gets a letter, with nothing to add to a new one.

/// A control in the window, from its accessibility element.
@MainActor
struct QuickControl {
    let element: NSObject
    let role: NSAccessibility.Role
    let title: String
    /// Nearest enclosing AppKit view when found, for hit-testing against overlays.
    private weak var owner: NSView?
    /// Enclosing scroll areas, so a control scrolled out of sight drops its letter.
    private let clips: [NSObject]

    var key: String { "control-\(ObjectIdentifier(element).hashValue)" }

    /// SwiftUI describes its views only once an accessibility client has asked about the app,
    /// which the app may do itself without any permission. It is answered on the thread that
    /// asks, drawing views to do so: never ask from another than the main one.
    private static func wake() {
        guard !awake else { return }
        awake = true
        var windows: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
    }

    private static var awake = false

    /// What a click acts on. Not text areas: editors have their numbers.
    private static let roles: Set<NSAccessibility.Role> = [
        .button, .menuButton, .popUpButton, .checkBox, .radioButton, .link, .disclosureTriangle, .textField, .comboBox,
    ]
    private static let smallest: CGFloat = 8

    /// Every control in `content` in sight, top to bottom. A transcript finds its own.
    static func inSight(in content: NSView) -> [QuickControl] {
        guard let window = content.window, WorkspacePreview.active(in: window) == nil else { return [] }
        wake()
        var found: [(control: QuickControl, frame: CGRect)] = []

        func visit(_ element: NSObject, clip: CGRect, owner: NSView, clips: [NSObject]) {
            // A button is described by its cell, which doesn't know that the button is hidden.
            let view = element as? NSView ?? (element as? NSCell)?.controlView
            if let view {
                guard isSeen(view), !(view is TranscriptDocumentView), !(view is ComposerTextView) else { return }
            }
            let currentOwner = view ?? owner
            let role = element.quickRole
            let frame = element.quickFrame
            if let role, roles.contains(role), element.quickEnabled {
                let shown = frame.intersection(clip)
                // Half scrolled out of sight, its letter would lie on something else.
                if !shown.isNull, shown.width >= smallest, shown.height >= max(smallest, frame.height / 2),
                   reaches(
                       element: element, owner: currentOwner,
                       screenPoint: CGPoint(x: shown.midX, y: shown.midY), in: content, window: window),
                   !found.contains(where: { same($0.frame, frame) }) {
                    let control = QuickControl(
                        element: element, role: role, title: element.quickTitle, owner: currentOwner, clips: clips)
                    found.append((control, frame))
                }
            }
            // What a list or a scroller holds is only in sight inside it.
            let nextClips = role == .scrollArea ? clips + [element] : clips
            let inner = role == .scrollArea ? clip.intersection(frame) : clip
            guard !inner.isNull else { return }
            for child in element.quickChildren { visit(child, clip: inner, owner: currentOwner, clips: nextClips) }
        }
        visit(content, clip: window.convertToScreen(content.convert(content.bounds, to: nil)), owner: content, clips: [])
        // Down the window, in screen coordinates, which run upwards.
        return found.sorted { ($0.frame.maxY, $1.frame.minX) > ($1.frame.maxY, $0.frame.minX) }.map(\.control)
    }

    private static func isSeen(_ view: NSView) -> Bool {
        sequence(first: view, next: \.superview).allSatisfy {
            !$0.isHidden && $0.alphaValue > 0.05 && ($0.layer?.opacity ?? 1) > 0.05
        }
    }

    /// A button in a button, or a view and the element standing for it.
    private static func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 3 && abs(a.maxX - b.maxX) < 3 && abs(a.minY - b.minY) < 3 && abs(a.maxY - b.maxY) < 3
    }

    /// Whether a click at `screenPoint` reaches `element`, not a preview, scrim or another
    /// hosting view sitting in front of it.
    private static func reaches(
        element: NSObject, owner: NSView, screenPoint: CGPoint, in content: NSView, window: NSWindow
    ) -> Bool {
        let point = window.convertPoint(fromScreen: screenPoint)
        guard let hit = content.superview?.hitTest(point) ?? content.hitTest(point) else { return false }
        if let view = element as? NSView ?? (element as? NSCell)?.controlView {
            return hit.isDescendant(of: view)
        }
        guard hit.isDescendant(of: owner) else { return false }
        return sequence(first: hit, next: \.superview)
            .prefix(while: { $0 !== owner })
            .allSatisfy { isHostChrome($0, inside: owner) }
    }

    /// Inside SwiftUI, hit-testing can land on a scroll clip or a SwiftUI group container.
    /// Any other view below `owner` (another hosting view, a scrim, a scroll view or control)
    /// is an AppKit view sitting in front of it.
    private static func isHostChrome(_ view: NSView, inside owner: NSView) -> Bool {
        if view is NSClipView { return owner is NSScrollView }
        let name = NSStringFromClass(type(of: view))
        return name.contains("SwiftUI") && !name.contains("HostingView") && !(view is NSScrollView)
    }

    /// Still attached to `content`, not removed, hidden or scrolled out of a lazy list.
    private func isAttached(in content: NSView, window: NSWindow) -> Bool {
        if let view = element as? NSView ?? (element as? NSCell)?.controlView {
            return view.window === window && view.isDescendant(of: content) && Self.isSeen(view)
        }
        guard let owner, owner.window === window, owner.isDescendant(of: content), Self.isSeen(owner) else {
            return false
        }
        var current: NSObject? = element
        for _ in 0..<64 {
            guard let node = current else { return false }
            if node === content || node === window { return true }
            if let view = node as? NSView, !Self.isSeen(view) { return false }
            current = node.quickParent
        }
        return false
    }

    /// The control's visible rect on screen if it is still the same reachable control, else nil.
    private func liveFrame(in content: NSView, window: NSWindow) -> CGRect? {
        guard WorkspacePreview.active(in: window) == nil,
              let owner, isAttached(in: content, window: window),
              element.quickEnabled, element.quickRole == role, element.quickTitle == title else { return nil }
        var clip = window.convertToScreen(content.convert(content.bounds, to: nil))
        for area in clips {
            guard area === content || area.quickParent != nil else { return nil }
            clip = clip.intersection(area.quickFrame)
            guard !clip.isNull else { return nil }
        }
        let frame = element.quickFrame
        let shown = frame.intersection(clip)
        guard !shown.isNull, shown.width >= Self.smallest, shown.height >= max(Self.smallest, frame.height / 2),
              Self.reaches(
                  element: element, owner: owner,
                  screenPoint: CGPoint(x: shown.midX, y: shown.midY), in: content, window: window) else {
            return nil
        }
        return shown
    }

    func target(in content: NSView) -> QuickClickTarget? {
        guard let window = content.window, let shown = liveFrame(in: content, window: window) else { return nil }
        return QuickClickTarget(
            key: key, frame: window.convertFromScreen(shown), title: title
        ) { [weak content] in
            // Recheck right before acting: a control may have moved, changed or been covered
            // since the last `follow()`.
            guard let content, let window = content.window, let shown = liveFrame(in: content, window: window) else {
                return AlertSound.play()
            }
            guard role != .textField, element.quickPress() else {
                // It takes only a real click: a gesture, or a field to type in.
                Self.click(window, at: shown)
                return
            }
        }
    }

    private static func click(_ window: NSWindow, at frame: CGRect) {
        let point = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0) else { return }
            // A field tracks the press until it sees the release, so that has to be waiting.
            NSApp.postEvent(event, atStart: false)
        }
    }
}

/// SwiftUI's elements answer these without declaring `NSAccessibilityProtocol`, so a cast to it
/// fails; and a label can come back as an attributed string.
private extension NSObject {
    private func quickValue(_ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return responds(to: selector) ? perform(selector)?.takeUnretainedValue() : nil
    }

    private var described: (any NSAccessibilityProtocol)? {
        guard ["accessibilityFrame", "isAccessibilityEnabled", "accessibilityPerformPress"]
            .allSatisfy({ responds(to: NSSelectorFromString($0)) }) else { return nil }
        return unsafeBitCast(self, to: (any NSAccessibilityProtocol).self)
    }

    var quickRole: NSAccessibility.Role? { (quickValue("accessibilityRole") as? String).map(NSAccessibility.Role.init(rawValue:)) }
    var quickFrame: CGRect { described?.accessibilityFrame() ?? .zero }
    var quickEnabled: Bool { described?.isAccessibilityEnabled() ?? false }
    var quickParent: NSObject? { quickValue("accessibilityParent") as? NSObject }
    var quickChildren: [NSObject] { (quickValue("accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject } ?? [] }
    func quickPress() -> Bool { described?.accessibilityPerformPress() ?? false }

    var quickTitle: String {
        for name in ["accessibilityLabel", "accessibilityTitle"] {
            let value = quickValue(name)
            if let text = value as? String ?? (value as? NSAttributedString)?.string, !text.isEmpty { return text }
        }
        return "Control"
    }
}
