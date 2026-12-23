import AppKit
import CodeEditSourceEditor
import SwiftUI
import WebKit

/// Decide the axis once per finger gesture. Momentum must never start another swipe,
/// even if switching spaces puts a different control under the pointer.
struct PCodeSidebarSwipe {
    enum Outcome: Equatable { case reveal, dismiss, unchanged }
    /// What a horizontal sidebar swipe switches: Spaces when the user has more than one,
    /// falling back to workspace surfaces (Sessions, Browser, Board, Terminal) otherwise.
    enum Target: Equatable { case spaces, surfaces }

    static func target(spaceCount: Int) -> Target {
        spaceCount > 1 ? .spaces : .surfaces
    }

    /// Direction step (+1 next, -1 previous) once a Space swipe passes the commit threshold.
    static func spaceStep(_ amount: CGFloat) -> Int? {
        guard abs(amount) >= 0.5 else { return nil }
        return amount > 0 ? 1 : -1
    }
    private(set) var horizontal: Bool?
    private(set) var distance: CGFloat = 0

    private var vertical: CGFloat = 0
    // Half a segment commits. Beyond one segment, keep the destination fixed.
    var progress: CGFloat { min(1, max(-1, -distance / 120)) }

    mutating func move(x: CGFloat, y: CGFloat) {
        guard horizontal != false else { return }
        distance += x
        vertical += y
        if horizontal == nil, max(abs(distance), abs(vertical)) >= 5 {
            horizontal = abs(distance) > abs(vertical) * 1.5
        }
    }

    static func preview(_ amount: CGFloat, index: Int, count: Int) -> CGFloat {
        let next = index + (amount > 0 ? 1 : -1)
        return (0..<count).contains(next) ? amount : amount / (4 + 6 * abs(amount))
    }

    /// The neighbouring tab a released swipe lands on, in display order; nil past either end.
    static func destination(_ amount: CGFloat, from focused: PCodeSurface, in spaces: [PCodeSurface]) -> PCodeSurface? {
        guard let index = spaces.firstIndex(of: focused) else { return nil }
        let offset = preview(amount, index: index, count: spaces.count)
        guard abs(offset) >= 0.5 else { return nil }
        let next = index + Int(offset.rounded())
        return spaces.indices.contains(next) ? spaces[next] : nil
    }

    func finish(open: Bool) -> Outcome {
        guard horizontal == true else { return .unchanged }
        if distance <= -36 { return .reveal }
        if open && distance >= 20 { return .dismiss }
        return .unchanged
    }
}

/// One window-event monitor, not one per session. A non-hitting background keeps
/// SwiftUI's click, menu and drag handling intact (including nested row buttons).
@MainActor
final class PCodeSwipeRegion: NSView {
    private static let regions = NSHashTable<PCodeSwipeRegion>.weakObjects()
    private static var monitor: Any?
    private static weak var tracking: PCodeSwipeRegion?
    private static weak var revealed: PCodeSwipeRegion?
    private static var gesture = PCodeSidebarSwipe()
    var setOpen: (Bool) -> Void = { _ in }
    weak var owner: PCodeWorkspace?
    var kind: PCodeSwipeMarker.Kind = .inbox
    var scrub: (CGFloat, Bool) -> Void = { _, _ in }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            Self.regions.remove(self)
            if Self.tracking === self { Self.cancel() }
            return
        }
        setAccessibilityIdentifier("pcode.rowSwipe")
        Self.regions.add(self)
        if Self.monitor == nil {
            Self.monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.scrollWheel, .leftMouseDown, .rightMouseDown, .keyDown]
            ) { event in
                Self.handle(event)
            }
        }
    }

    /// `visibleRect` alone is not enough: views no longer clip to bounds by default
    /// (macOS 14), so it spans the ancestors' visible area and a child marker (such as
    /// the 24pt space-dot bar) would claim swipes outside its own bounds.
    private func contains(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        return window === event.window && !isHiddenOrHasHiddenAncestor
            && bounds.contains(point) && visibleRect.contains(point)
    }

    static func region(at event: NSEvent) -> PCodeSwipeRegion? {
        // The browser space bar is nested inside the workspace sidebar.
        guard let region = regions.allObjects.filter({ $0.contains(event) }).max(by: { $0.kind.rawValue < $1.kind.rawValue }) else { return nil }
        // A split pane can cover a non-hitting sidebar marker. Let the actual
        // page own the entire gesture, even before its direction is known.
        guard !PCodeNavigationSwipe.reserved(PCodeNavigationSwipe.hitView(at: event), forScroll: false) else { return nil }
        return region
    }

    private static func cancel() {
        let old = tracking
        tracking = nil
        if gesture.horizontal == true { old?.scrub(0, true) }
    }

    static func dismiss() {
        revealed?.setOpen(false)
        revealed = nil
    }

    private static func handle(_ event: NSEvent) -> NSEvent? {
        guard event.type == .scrollWheel else {
            guard let revealed else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { dismiss(); return nil }
            } else if !revealed.contains(event) { dismiss() }
            return event
        }
        guard event.hasPreciseScrollingDeltas, !event.phase.isEmpty,
              event.momentumPhase.isEmpty else { return event }
        if event.phase.contains(.began) {
            cancel()
            tracking = event.window?.contentView?.subviews.contains(where: { $0 is PCodeWorkspacePreview }) == true
                ? nil : region(at: event)
            gesture = PCodeSidebarSwipe()
            if tracking !== revealed { dismiss() }
        }
        guard let row = tracking, row.window === event.window else { return event }
        if event.phase.contains(.cancelled) || (row.owner.map { !$0.allowsSidebarSwipe(in: event.window) } ?? false) {
            cancel()
            return gesture.horizontal == true ? nil : event
        }
        gesture.move(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
        if gesture.horizontal == false { tracking = nil; dismiss(); return event }
        if row.kind != .inbox, gesture.horizontal == true {
            let ended = event.phase.contains(.ended)
            if ended { tracking = nil }
            row.scrub(gesture.progress, ended)
            return nil
        }
        if event.phase.contains(.ended) {
            tracking = nil
            switch gesture.finish(open: row === revealed) {
            case .reveal: revealed = row; row.setOpen(true)
            case .dismiss: dismiss()
            case .unchanged: break
            }
        }
        return gesture.horizontal == true ? nil : event
    }
}

extension PCodeWorkspace {
    @MainActor func allowsSidebarSwipe(in window: NSWindow?) -> Bool {
        guard let window, window.isKeyWindow, window.attachedSheet == nil, NSApp.modalWindow == nil,
              !showingDirectoryPicker, !showingQuickAddTask, !sessionSearch.isActive,
              PCode.keyboardPicker(in: window) == nil, PCode.keyboardOverlay(in: window) == nil
        else { return false }
        return true
    }
}

final class PCodeSpaceSwipeProgress: ObservableObject {
    @Published var amount: CGFloat = 0
}

final class PCodeSpaceSwipeStep: ObservableObject {
    @Published var step: Int?
}

struct PCodeSwipeMarker: NSViewRepresentable {
    enum Kind: Int { case workspace, inbox, browser }
    let kind: Kind
    var owner: PCodeWorkspace? = nil
    var setOpen: (Bool) -> Void = { _ in }
    var scrub: (CGFloat, Bool) -> Void = { _, _ in }

    /// Sidebar swipe: prioritizes switching Spaces when multiple exist, falling back to
    /// switching surfaces (Sessions, Browser, Board, Terminal) when there is only one Space.
    /// Pass `inlineBrowser: true` for Browser's inline tab sidebar so its horizontal nudge
    /// stays isolated from the main sidebar in split layouts.
    static func workspace(_ workspace: PCodeWorkspace, inlineBrowser: Bool = false) -> Self {
        Self(kind: .workspace, owner: workspace, scrub: { amount, ended in
            let spaceProgress = inlineBrowser ? workspace.inlineSpaceSwipe : workspace.activeSpaceSwipe
            switch PCodeSidebarSwipe.target(spaceCount: workspace.browserRegistry.spaces.count) {
            case .spaces:
                if workspace.spaceSwipe.amount != 0 { workspace.spaceSwipe.amount = 0 }
                Self.scrubSpace(workspace, progress: spaceProgress, amount: amount, ended: ended)
            case .surfaces:
                if spaceProgress.amount != 0 { spaceProgress.amount = 0 }
                if workspace.spaceSwipePreview.step != nil { workspace.spaceSwipePreview.step = nil }
                Self.scrubSurface(workspace, amount: amount, ended: ended)
            }
        })
    }

    /// Always switches surfaces (used on the compact title-bar surface switcher).
    static func surfaces(_ workspace: PCodeWorkspace) -> Self {
        Self(kind: .workspace, owner: workspace, scrub: { amount, ended in
            Self.scrubSurface(workspace, amount: amount, ended: ended)
        })
    }

    /// Direction step (+1 next, -1 previous) once a Space swipe passes the commit threshold.
    static func spaceStep(_ amount: CGFloat) -> Int? {
        PCodeSidebarSwipe.spaceStep(amount)
    }

    /// Always switches Spaces (used on the bottom Space strip).
    static func browserSpace(_ workspace: PCodeWorkspace) -> Self {
        Self(kind: .browser, owner: workspace, scrub: { amount, ended in
            Self.scrubSpace(workspace, progress: workspace.activeSpaceSwipe, amount: amount, ended: ended)
        })
    }

    @MainActor
    private static func scrubSurface(_ workspace: PCodeWorkspace, amount: CGFloat, ended: Bool) {
        let spaces = PCodeSurface.available(boardEnabled: PCodeTaskBoardVisibility.shared.enabled)
        guard let index = spaces.firstIndex(of: workspace.spaceLayout.focused) else {
            workspace.spaceSwipe.amount = 0
            return
        }
        if ended {
            workspace.spaceSwipe.amount = 0
            if let next = PCodeSidebarSwipe.destination(amount, from: spaces[index], in: spaces) {
                workspace.activateSurface(next)
            }
        } else {
            workspace.spaceSwipe.amount = PCodeSidebarSwipe.preview(amount, index: index, count: spaces.count)
        }
    }

    @MainActor
    private static func scrubSpace(
        _ workspace: PCodeWorkspace,
        progress: PCodeSpaceSwipeProgress,
        amount: CGFloat,
        ended: Bool
    ) {
        guard workspace.browserRegistry.spaces.count > 1 else {
            if progress.amount != 0 { progress.amount = 0 }
            if workspace.spaceSwipePreview.step != nil { workspace.spaceSwipePreview.step = nil }
            return
        }
        if ended {
            if progress.amount != 0 { progress.amount = 0 }
            if workspace.spaceSwipePreview.step != nil { workspace.spaceSwipePreview.step = nil }
            if let step = PCodeSidebarSwipe.spaceStep(amount),
               let next = workspace.browserRegistry.adjacentSpace(step, from: workspace.activeSpaceID) {
                workspace.switchSpace(next.id)
            }
        } else {
            progress.amount = amount
            let nextStep = PCodeSidebarSwipe.spaceStep(amount)
            if workspace.spaceSwipePreview.step != nextStep {
                workspace.spaceSwipePreview.step = nextStep
            }
        }
    }

    func makeNSView(context: Context) -> PCodeSwipeRegion { PCodeSwipeRegion() }
    func updateNSView(_ view: PCodeSwipeRegion, context: Context) {
        view.owner = owner
        view.kind = kind
        view.setOpen = setOpen
        view.scrub = scrub
    }
}

/// Subtle horizontal follow while two-finger scrubbing between Spaces in the sidebar.
/// Isolated in its own modifier and scoped to the offset effect so live scroll deltas
/// never re-evaluate the sidebar list or animate row swaps on commit.
struct PCodeSpaceSwipeOffset: ViewModifier {
    @ObservedObject var swipe: PCodeSpaceSwipeProgress
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let offset = reduceMotion ? 0 : -swipe.amount * 10
        let animation: Animation? = reduceMotion || swipe.amount != 0
            ? nil
            : .spring(response: 0.24, dampingFraction: 0.85)
        content
            .animation(animation) { view in
                view.offset(x: offset)
            }
            .clipped()
    }
}

/// Compact destination pill shown over the inline browser sidebar when swiping Spaces
/// while the main sidebar (and its `PCodeSpaceBar`) is hidden.
private struct PCodeInlineSpaceSwipePreviewPill: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var preview: PCodeSpaceSwipeStep
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let target: PCodeSpace? = preview.step.flatMap {
            workspace.browserRegistry.adjacentSpace($0, from: workspace.activeSpaceID)
        }
        Group {
            if let target {
                HStack(spacing: 5) {
                    if let icon = target.icon, target.iconIsEmoji {
                        Text(icon).font(.system(size: 11))
                    } else if let icon = target.icon, !icon.isEmpty {
                        Image(systemName: icon)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(target.tint)
                    } else {
                        Circle().fill(target.tint).frame(width: 7, height: 7)
                    }
                    Text(target.name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule(style: .continuous))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(target.tint.opacity(0.35), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
                .padding(.bottom, 10)
                .transition(.opacity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: target?.id)
    }
}

extension View {
    /// Attaches inline-sidebar Space swipe handling (isolated horizontal nudge plus a compact
    /// Space preview pill when the main sidebar's footer is hidden).
    @ViewBuilder
    func pcodeInlineSpaceSwipe(marker: PCodeSwipeMarker, showPreviewPill: Bool) -> some View {
        if let workspace = marker.owner {
            self
                .modifier(PCodeSpaceSwipeOffset(swipe: workspace.inlineSpaceSwipe))
                .overlay(alignment: .bottom) {
                    if showPreviewPill {
                        PCodeInlineSpaceSwipePreviewPill(
                            workspace: workspace, preview: workspace.spaceSwipePreview)
                    }
                }
                .background(PCodeSwipeMarker.workspace(workspace, inlineBrowser: true))
        } else {
            self.background(marker)
        }
    }
}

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
            .clippedBesideSidebar()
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

    @MainActor static func hitView(at event: NSEvent) -> NSView? {
        guard let root = event.window?.contentView else { return nil }
        let point = event.locationInWindow
        return root.hitTest(root.superview?.convert(point, from: nil) ?? point)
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
            guard let workspace, let window, window === workspace.window,
                  workspace.allowsSidebarSwipe(in: window), !workspace.peek.isShowing,
                  window.contentView?.subviews.contains(where: { $0 is PCodeWorkspacePreview }) != true
            else { return nil }
            return workspace
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, !tracking else { return false }
            let direction: PCodeNavigationDirection?
            switch event.type {
            case .keyDown:
                direction = .shortcut(PCodeShortcut.key(of: event), modifiers: event.modifierFlags)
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
                guard let hit = PCodeNavigationSwipe.hitView(at: event) else { return false }
                guard !PCodeNavigationSwipe.reserved(hit, forScroll: event.type == .scrollWheel,
                                                    boardDirection: workspace.showingBoard ? direction : nil) else { return false }
                if event.type == .scrollWheel {
                    // Row markers are non-hitting siblings, not ancestors of the hit view.
                    guard bounds.contains(convert(point, from: nil)), !workspace.browser.isFullWidth,
                          PCodeSwipeRegion.region(at: event) == nil else { return false }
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
