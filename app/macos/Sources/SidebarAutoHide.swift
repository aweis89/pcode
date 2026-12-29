import AppKit
import Combine

/// What the auto-hiding sidebar needs from the workspace that shows it.
protocol SidebarAutoHideHost: AnyObject {
    var window: NSWindow? { get }
    var showingDirectoryPicker: Bool { get }
    /// True while the workspace needs a revealed sidebar kept open (session search, Peek).
    var sidebarHideBlocked: Bool { get }
    func effectiveSidebarWidth(in totalWidth: CGFloat) -> CGFloat
    /// Auto-hide is about to turn on, so the sidebar is about to go out of sight.
    func sidebarAutoHideWillTurnOn()
    /// The sidebar just slid out of sight; put focus back where the user was typing.
    func sidebarDidHide()
}

/// The auto-hiding sidebar: whether it hides, whether it's slid open, and the hover
/// timers and mouse monitor that open and close it.
///
/// Its own object rather than workspace state so that sliding the sidebar open and
/// shut redraws only the views that watch it, not everything observing the workspace.
final class SidebarAutoHide: ObservableObject {
    // The title bar and workspace layout already observe this object. A divider
    // drag must not wake every workspace observer.
    private static let widthKey = "PCodeWorkspaceSidebarWidth"
    @Published var width: CGFloat {
        didSet { defaults.set(Double(width), forKey: Self.widthKey) }
    }

    static let defaultsKey = "PCodeWorkspaceSidebarAutoHide"
    private static let revealDelay: TimeInterval = 0.05
    private static let hideDelay: TimeInterval = 0.22

    weak var host: SidebarAutoHideHost?

    /// When true, the sidebar hides off the left edge and slides the layout over on hover.
    @Published var autoHide: Bool {
        didSet {
            defaults.set(autoHide, forKey: Self.defaultsKey)
            if !autoHide {
                cancelReveal()
                cancelHide()
                revealed = false
            }
            syncMouseMonitor()
        }
    }

    /// Opened for something that never took the keyboard, so hiding has none to give back.
    private var focusStayed = false

    /// Whether the auto-hiding sidebar is currently slid open.
    @Published var revealed = false

    var visible: Bool {
        DestinationLayout.sidebarVisible(autoHide: autoHide, revealed: revealed)
    }

    /// True while the user is dragging the sidebar's right resize handle.
    var isResizing = false {
        didSet {
            if isResizing { cancelHide() }
        }
    }

    /// The pointer need not be over the sidebar during a keyboard resize.
    var dividerFocused = false {
        didSet {
            if dividerFocused { cancelHide() } else { scheduleHideIfPointerOutside() }
        }
    }

    /// True while a Finder folder drag is hovering over the sidebar.
    var isDropTargeted = false {
        didSet {
            if isDropTargeted {
                cancelHide()
            } else {
                scheduleHideIfPointerOutside()
            }
        }
    }

    /// A popover hangs off the sidebar, which would take it along if it hid.
    var isShowingPopover = false {
        didSet {
            guard oldValue != isShowingPopover else { return }
            if isShowingPopover { cancelHide() } else { scheduleHideIfPointerOutside() }
        }
    }

    /// True while the user is dragging a sidebar project folder to reorder it.
    var isDraggingFolder = false {
        didSet {
            if isDraggingFolder {
                cancelHide()
            } else {
                scheduleHideIfPointerOutside()
            }
        }
    }

    /// Open menus; the sidebar stays put while any is tracking.
    private(set) var menuTrackingDepth = 0

    private let defaults: UserDefaults
    private var monitoringActive = false
    private var mouseMonitor: Any?
    private var revealWork: DispatchWorkItem?
    private var hideWork: DispatchWorkItem?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.double(forKey: Self.widthKey)
        width = stored > 0
            ? SidebarLayout.clampedWidth(CGFloat(stored), totalWidth: 0)
            : SidebarLayout.defaultWidth
        autoHide = defaults.bool(forKey: Self.defaultsKey)
    }

    deinit {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
    }

    func toggleAutoHide() {
        // Hiding the sidebar puts its search away too, rather than strand it out of sight.
        if !autoHide { host?.sidebarAutoHideWillTurnOn() }
        cancelReveal()
        cancelHide()
        isResizing = false
        if autoHide {
            autoHide = false
        } else {
            revealed = false
            autoHide = true
            host?.sidebarDidHide()
        }
    }

    /// Slides an auto-hidden sidebar open now, for something that needs it on screen.
    /// `keepingFocus` if the keyboard stays where it is, wherever that is.
    func reveal(keepingFocus: Bool = false) {
        guard autoHide else { return }
        cancelHide()
        focusStayed = keepingFocus
        revealed = true
    }

    func startMonitoring() {
        monitoringActive = true
        syncMouseMonitor()
    }

    func stopMonitoring() {
        monitoringActive = false
        cancelReveal()
        cancelHide()
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
    }

    func menuDidBeginTracking() {
        menuTrackingDepth += 1
        cancelHide()
    }

    func menuDidEndTracking() {
        menuTrackingDepth = max(0, menuTrackingDepth - 1)
        scheduleHideIfPointerOutside()
    }

    func hoverChanged(_ hovering: Bool) {
        guard autoHide else { return }
        if hovering {
            cancelHide()
        } else {
            scheduleHideIfPointerOutside()
        }
    }

    func scheduleHide() {
        guard canAutoHide else { return }
        cancelHide()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.canAutoHide, !self.isPointerInsideRevealedSidebar() else { return }
            // Keep the workspace drop zones stationary until the drag ends,
            // even when the pointer stops moving outside the sidebar.
            if NSEvent.pressedMouseButtons & 1 != 0 {
                self.scheduleHide()
                return
            }
            self.hideRevealed()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hideDelay, execute: work)
    }

    func scheduleHideIfPointerOutside() {
        guard canAutoHide else { return }
        if !isPointerInsideRevealedSidebar() {
            scheduleHide()
        }
    }

    func windowDidResignKey() {
        cancelReveal()
        guard canAutoHide else { return }
        cancelHide()
        revealed = false
    }

    func windowWillClose() {
        cancelReveal()
        cancelHide()
        isResizing = false
        isDropTargeted = false
        isDraggingFolder = false
        isShowingPopover = false
        revealed = false
        dividerFocused = false
    }

    private var canAutoHide: Bool {
        autoHide && revealed
            && !(host?.sidebarHideBlocked ?? false)
            && !isResizing
            && !dividerFocused
            && !isDropTargeted
            && !isDraggingFolder
            && !isShowingPopover
            && menuTrackingDepth == 0
            && host?.window?.attachedSheet == nil
    }

    private func syncMouseMonitor() {
        if monitoringActive && autoHide {
            guard mouseMonitor == nil else { return }
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
                self?.handleMouseMoved(event)
                return event
            }
        } else if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
    }

    private func handleMouseMoved(_ event: NSEvent) {
        guard autoHide, let host, let window = host.window, event.window === window,
              window.isKeyWindow, window.attachedSheet == nil,
              !host.showingDirectoryPicker
        else { return }
        if !revealed {
            let bounds = window.contentLayoutRect
            let point = event.locationInWindow
            if event.type == .mouseMoved && NSEvent.pressedMouseButtons == 0
                && SidebarLayout.shouldReveal(at: point, in: bounds) {
                scheduleReveal()
            } else {
                cancelReveal()
            }
        } else {
            cancelReveal()
            if isPointerInsideRevealedSidebar() {
                cancelHide()
            } else {
                scheduleHide()
            }
        }
    }

    private func isPointerInsideRevealedSidebar() -> Bool {
        guard let host, let window = host.window else { return false }
        // The whole window's height: Conductor and Extensions sit over the sidebar in the title bar.
        let bounds = CGRect(origin: .zero, size: window.frame.size)
        let width = host.effectiveSidebarWidth(in: bounds.width)
        let point = window.mouseLocationOutsideOfEventStream
        return SidebarLayout.isInsideRevealedZone(at: point, in: bounds, sidebarWidth: width)
    }

    private func cancelReveal() {
        revealWork?.cancel()
        revealWork = nil
    }

    private func scheduleReveal() {
        guard revealWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.revealWork = nil
            guard self.autoHide, !self.revealed, let host = self.host,
                  let window = host.window, window.isKeyWindow,
                  window.attachedSheet == nil, !host.showingDirectoryPicker,
                  NSEvent.pressedMouseButtons == 0
            else { return }
            let point = window.mouseLocationOutsideOfEventStream
            if SidebarLayout.shouldReveal(at: point, in: window.contentLayoutRect) {
                self.reveal()
            }
        }
        revealWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealDelay, execute: work)
    }

    private func cancelHide() {
        hideWork?.cancel()
        hideWork = nil
    }

    private func hideRevealed() {
        guard revealed else { return }
        cancelHide()
        revealed = false
        if !focusStayed { host?.sidebarDidHide() }
        focusStayed = false
    }
}
