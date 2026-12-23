import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// Arrow keys move the divider on screen. Accessibility increment always grows the
/// named pane, including right-hand panes whose divider moves left as they grow.
struct PCodeDividerControls: ViewModifier {
    enum Growth {
        case left, right, up, down

        func step(for key: KeyEquivalent) -> CGFloat? {
            switch (self, key) {
            case (.left, .leftArrow), (.right, .rightArrow), (.up, .upArrow), (.down, .downArrow): 20
            case (.left, .rightArrow), (.right, .leftArrow), (.up, .downArrow), (.down, .upArrow): -20
            default: nil
            }
        }
    }

    let label: String
    let size: CGFloat
    var growth: Growth = .right
    var actionTitle = "Reset size"
    let action: () -> Void
    let resize: (CGFloat) -> Void

    func body(content: Content) -> some View {
        content
            .focusable(interactions: .activate)
            .onKeyPress { press in
                guard press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else {
                    return .ignored
                }
                if press.key == .return || press.key == .space {
                    if press.phase == .down { action() }
                    return .handled
                }
                guard let step = growth.step(for: press.key) else { return .ignored }
                resize(size + step)
                return .handled
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(label))
            .accessibilityValue("\(Int(size.rounded())) points")
            .accessibilityAdjustableAction { direction in
                resize(size + (direction == .increment ? 20 : -20))
            }
            .accessibilityAction(named: Text(actionTitle), action)
    }
}

/// AppKit-backed resize handle with reliable cursor tracking (`resetCursorRects` + `cursorUpdate`)
/// and screen-space dragging so sibling `NSView`s (like Ghostty's terminal) never steal the cursor.
struct PCodeResizeHandle: NSViewRepresentable {
    enum Orientation {
        case horizontal
        case vertical
    }

    let orientation: Orientation
    var verticalConstraint: PCodeSidebarLayout.FolderResizeCursorDirection = .both
    var onHover: ((Bool) -> Void)?
    var onDoubleClick: (() -> Void)?
    var onDragStart: (() -> Void)?
    var onDragChanged: ((CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?

    func makeNSView(context: Context) -> HandleView {
        let view = HandleView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: HandleView, context: Context) {
        view.orientation = orientation
        view.verticalConstraint = verticalConstraint
        view.onHover = onHover
        view.onDoubleClick = onDoubleClick
        view.onDragStart = onDragStart
        view.onDragChanged = onDragChanged
        view.onDragEnded = onDragEnded
    }

    static func dismantleNSView(_ view: HandleView, coordinator: ()) {
        view.reset(deferCallbacks: true)
    }

    final class HandleView: NSView {
        var orientation: Orientation = .horizontal {
            didSet {
                if orientation != oldValue { window?.invalidateCursorRects(for: self) }
            }
        }
        var verticalConstraint: PCodeSidebarLayout.FolderResizeCursorDirection = .both {
            didSet {
                guard verticalConstraint != oldValue else { return }
                window?.invalidateCursorRects(for: self)
                if dragOrigin != nil {
                    cursor.set()
                } else if isHovered {
                    if let window, window.isKeyWindow,
                       bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
                        cursor.set()
                    } else {
                        isHovered = false
                        NSCursor.arrow.set()
                        let endHover = onHover
                        DispatchQueue.main.async { endHover?(false) }
                    }
                }
            }
        }
        var onHover: ((Bool) -> Void)?
        var onDoubleClick: (() -> Void)?
        var onDragStart: (() -> Void)?
        var onDragChanged: ((CGFloat) -> Void)?
        var onDragEnded: (() -> Void)?

        private var trackingArea: NSTrackingArea?
        private var dragOrigin: NSPoint?
        private var isHovered = false
        private var resignObserver: NSObjectProtocol?

        deinit {
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        }

        /// Ends any in-flight hover or drag. Called when the view leaves its window, is dismantled,
        /// or the window resigns key mid-drag (so `mouseUp` never arrives), so callers' drag guards
        /// and highlight state never get stuck. Pass `deferCallbacks: true` from SwiftUI teardown hooks
        /// (`dismantleNSView` / `viewWillMove(toWindow:)`) to avoid mutating `@State` mid-update.
        func reset(deferCallbacks: Bool = false) {
            let hadDrag = dragOrigin != nil
            let hadHover = isHovered
            dragOrigin = nil
            isHovered = false
            if hadHover {
                NSCursor.arrow.set()
            }
            let endDrag = hadDrag ? onDragEnded : nil
            let endHover = hadHover ? onHover : nil
            if deferCallbacks {
                if endDrag != nil || endHover != nil {
                    DispatchQueue.main.async {
                        endDrag?()
                        endHover?(false)
                    }
                }
            } else {
                endDrag?()
                endHover?(false)
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window {
                reset(deferCallbacks: true)
                if let resignObserver {
                    NotificationCenter.default.removeObserver(resignObserver)
                    self.resignObserver = nil
                }
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, resignObserver == nil else { return }
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.reset() }
            }
        }

        private func setHovered(_ hovered: Bool) {
            guard hovered != isHovered else { return }
            isHovered = hovered
            onHover?(hovered)
        }

        private var cursor: NSCursor {
            switch orientation {
            case .horizontal:
                return .resizeLeftRight
            case .vertical:
                switch verticalConstraint {
                case .both: return .resizeUpDown
                case .upOnly: return .resizeUp
                case .downOnly: return .resizeDown
                }
            }
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: cursor)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func cursorUpdate(with event: NSEvent) {
            cursor.set()
        }

        override func mouseEntered(with event: NSEvent) {
            cursor.set()
            setHovered(true)
        }

        override func mouseExited(with event: NSEvent) {
            if dragOrigin == nil {
                setHovered(false)
                NSCursor.arrow.set()
            }
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                onDoubleClick?()
                return
            }
            dragOrigin = NSEvent.mouseLocation
            cursor.set()
            onDragStart?()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let origin = dragOrigin else { return }
            let current = NSEvent.mouseLocation
            let delta: CGFloat = orientation == .horizontal
                ? current.x - origin.x
                : origin.y - current.y
            cursor.set()
            onDragChanged?(delta)
        }

        override func mouseUp(with event: NSEvent) {
            guard dragOrigin != nil else { return }
            dragOrigin = nil
            onDragEnded?()
            let local = convert(event.locationInWindow, from: nil)
            if !bounds.contains(local) {
                setHovered(false)
                NSCursor.arrow.set()
            }
        }
    }
}
