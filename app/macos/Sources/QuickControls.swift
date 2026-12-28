import AppKit

// Click by letter outside the transcript. Buttons drawn by SwiftUI are not views, and nearly
// two thousand of them could never all opt in, so this reads the tree the app already keeps for
// VoiceOver: whatever says it can be pressed gets a letter, with nothing to add to a new one.

/// A control in the window, from its accessibility element.
@MainActor
struct QuickControl {
    let element: NSObject
    let title: String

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
        guard let window = content.window else { return [] }
        wake()
        var found: [(control: QuickControl, frame: CGRect)] = []

        func visit(_ element: NSObject, clip: CGRect) {
            // A button is described by its cell, which doesn't know that the button is hidden.
            if let view = element as? NSView ?? (element as? NSCell)?.controlView {
                guard isSeen(view), !(view is TranscriptDocumentView), !(view is ComposerTextView) else { return }
            }
            let role = element.quickRole
            let frame = element.quickFrame
            if let role, roles.contains(role), element.quickEnabled {
                let shown = frame.intersection(clip)
                // Half scrolled out of sight, its letter would lie on something else.
                if !shown.isNull, shown.width >= smallest, shown.height >= max(smallest, frame.height / 2),
                   !found.contains(where: { same($0.frame, frame) }) {
                    found.append((QuickControl(element: element, title: element.quickTitle), frame))
                }
            }
            // What a list or a scroller holds is only in sight inside it.
            let inner = role == .scrollArea ? clip.intersection(frame) : clip
            guard !inner.isNull else { return }
            for child in element.quickChildren { visit(child, clip: inner) }
        }
        visit(content, clip: window.convertToScreen(content.convert(content.bounds, to: nil)))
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

    func target(in window: NSWindow) -> QuickClickTarget? {
        let frame = element.quickFrame
        guard frame.width >= Self.smallest, frame.height >= Self.smallest else { return nil }
        return QuickClickTarget(
            key: "control-\(ObjectIdentifier(element).hashValue)", frame: window.convertFromScreen(frame), title: title
        ) { [weak window] in
            guard element.quickRole != .textField, element.quickPress() else {
                // It takes only a real click: a gesture, or a field to type in.
                window.map { Self.click($0, at: element.quickFrame) }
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
