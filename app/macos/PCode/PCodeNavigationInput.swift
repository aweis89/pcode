import AppKit
import CodeEditSourceEditor
import SwiftUI
import WebKit

/// Keep the live detail mounted while the user scrubs. Changing the selection early
/// would focus a different editor and mark a session read even on a cancelled swipe.
struct PCodeNavigationTransition: ViewModifier {
    let workspace: PCodeWorkspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var amount: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .offset(x: reduceMotion ? 0 : amount * 100)
            .opacity(1 - abs(amount))
            .overlay(alignment: amount >= 0 ? .leading : .trailing) {
                if amount != 0 {
                    let title = amount > 0 ? workspace.navigationBackTitle : workspace.navigationForwardTitle
                    Label(title ?? (amount > 0 ? "Back" : "Forward"),
                          systemImage: amount > 0 ? "chevron.left" : "chevron.right")
                        .lineLimit(1)
                        .font(.headline)
                        .padding(12)
                        .background(.regularMaterial, in: Capsule())
                        .offset(x: reduceMotion ? 0 : (amount > 0 ? -1 : 1) * 80 * (1 - abs(amount)))
                        .padding(8)
                        .opacity(min(1, abs(amount) * 2))
                        .accessibilityHidden(true)
                }
            }
            .clipped()
            .background(PCodeNavigationInput(workspace: workspace, amount: $amount))
    }
}

enum PCodeNavigationDirection {
    case back, forward

    static func shortcut(
        _ key: String?, modifiers: NSEvent.ModifierFlags, shortcuts: PCodeShortcutStore = .shared
    ) -> Self? {
        if shortcuts.matches(.navigateBack, characters: key, modifiers: modifiers) { return .back }
        if shortcuts.matches(.navigateForward, characters: key, modifiers: modifiers) { return .forward }
        return nil
    }

    static func mouseButton(_ number: Int) -> Self? {
        switch number {
        case 3: return .back
        case 4: return .forward
        default: return nil
        }
    }

    func commits(progress: CGFloat, complete: Bool) -> Bool {
        complete && progress == (self == .back ? 1 : -1)
    }

    @MainActor func available(in workspace: PCodeWorkspace) -> Bool {
        self == .back ? workspace.canNavigateBack : workspace.canNavigateForward
    }

    @MainActor func navigate(in workspace: PCodeWorkspace) {
        if self == .back { workspace.navigateBack() } else { workspace.navigateForward() }
    }
}

/// Decide once per physical gesture. Never pick up the tail of a vertical scroll
/// or a scroll that started inside a nested view and crossed its edge.
struct PCodeNavigationSwipe {
    private var undecided = false

    mutating func begin(phase: NSEvent.Phase, dx: CGFloat, dy: CGFloat) -> PCodeNavigationDirection? {
        if phase == .began { undecided = true }
        guard phase == .began || phase == .changed else {
            undecided = false
            return nil
        }
        guard undecided, dx != 0 || dy != 0 else { return nil }
        undecided = false
        guard abs(dx) > 1.5 * abs(dy) else { return nil }
        return dx > 0 ? .back : .forward
    }

    @MainActor static func reserved(_ hit: NSView?, forScroll: Bool, boardDirection: PCodeNavigationDirection? = nil) -> Bool {
        var view = hit
        while let current = view {
            if current is WKWebView || current is Ghostty.SurfaceView || current.nextResponder is TextViewController {
                return true
            }
            if forScroll {
                if current is PCodeCodeBlockView || current is PCodeDiffScrollView || current is PCodeHorizontalBlockScrollView
                    || current.accessibilityIdentifier() == "pcode.rowSwipe" { return true }
                if let scroll = current as? NSScrollView, let document = scroll.documentView,
                   document.frame.width > scroll.contentSize.width + 1 {
                    // Only yield a fresh outward swipe at the board's edge.
                    guard let boardDirection else { return true }
                    let visible = scroll.documentVisibleRect
                    if boardDirection == .back ? visible.minX > document.bounds.minX + 1
                                               : visible.maxX < document.bounds.maxX - 1 { return true }
                }
            }
            view = current.superview
        }
        return false
    }
}

/// The transparent view supplies window-local bounds, excluding the title bar
/// and sidebar. It never takes hit tests or becomes first responder.
private struct PCodeNavigationInput: NSViewRepresentable {
    let workspace: PCodeWorkspace
    @Binding var amount: CGFloat

    func makeNSView(context: Context) -> Monitor { Monitor() }

    func updateNSView(_ view: Monitor, context: Context) {
        view.workspace = workspace
        view.amount = $amount
    }

    final class Monitor: NSView {
        weak var workspace: PCodeWorkspace?
        var amount: Binding<CGFloat>?
        private var monitor: Any?
        private var swipe = PCodeNavigationSwipe()
        private var tracking = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .otherMouseDown, .scrollWheel]) {
                [weak self] event in
                self?.handle(event) == true ? nil : event
            }
        }

        private var activeWorkspace: PCodeWorkspace? {
            guard let workspace, let window, window === workspace.window, window.isKeyWindow,
                  window.attachedSheet == nil, NSApp.modalWindow == nil,
                  window.contentView?.subviews.contains(where: { $0 is PCodeWorkspacePreview }) != true,
                  !workspace.showingDirectoryPicker, !workspace.showingQuickAddTask,
                  !workspace.peek.isShowing, !workspace.sessionSearchActive,
                  PCode.keyboardPicker(in: window) == nil, PCode.keyboardOverlay(in: window) == nil
            else { return nil }
            return workspace
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, !tracking else { return false }
            let direction: PCodeNavigationDirection?
            switch event.type {
            case .keyDown:
                direction = .shortcut(event.charactersIgnoringModifiers, modifiers: event.modifierFlags)
                guard direction != nil,
                      !PCodeNavigationSwipe.reserved(window.firstResponder as? NSView, forScroll: false)
                else { return false }
            case .otherMouseDown:
                direction = .mouseButton(event.buttonNumber)
            case .scrollWheel:
                guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty,
                      NSEvent.isSwipeTrackingFromScrollEventsEnabled else { return false }
                direction = swipe.begin(phase: event.phase, dx: event.scrollingDeltaX, dy: event.scrollingDeltaY)
            default: return false
            }
            guard let direction, let workspace = activeWorkspace, direction.available(in: workspace) else { return false }
            if event.type != .keyDown {
                let point = event.locationInWindow
                guard let root = window.contentView else { return false }
                let hit = root.hitTest(root.superview?.convert(point, from: nil) ?? point)
                guard !PCodeNavigationSwipe.reserved(hit, forScroll: event.type == .scrollWheel,
                                                    boardDirection: workspace.showingBoard ? direction : nil) else { return false }
                if event.type == .scrollWheel {
                    // Row markers are non-hitting siblings, not ancestors of the hit view.
                    guard bounds.contains(convert(point, from: nil)), !workspace.isGlobalBrowserFullWidth,
                          PCodeRowSwipeRegion.region(at: event) == nil else { return false }
                    track(event, direction: direction)
                    return true
                }
            }
            direction.navigate(in: workspace)
            return true
        }

        private func track(_ event: NSEvent, direction: PCodeNavigationDirection) {
            tracking = true
            // AppKit handles reversal, velocity and settling to exactly -1, 0 or 1.
            // .ended is finger lift, not the final animation frame.
            event.trackSwipeEvent(options: [.lockDirection, .clampGestureAmount],
                                  dampenAmountThresholdMin: -1, max: 1) { [weak self] progress, _, complete, stop in
                guard let self, let workspace = self.activeWorkspace, direction.available(in: workspace) else {
                    self?.tracking = false
                    self?.amount?.wrappedValue = 0
                    stop.pointee = true
                    return
                }
                self.amount?.wrappedValue = complete ? 0 : progress
                if complete { self.tracking = false }
                if direction.commits(progress: progress, complete: complete) { direction.navigate(in: workspace) }
            }
        }
    }
}
