import AppKit

/// Window state follows the window, not the Space. Records are most-recent-first;
/// the first valid record is the one the primary window should display.
struct PCodeWorkspaceWindowState: Codable, Equatable {
    let spaceID: UUID
    let frame: NSRect

    static func restored(from data: Data?, available: Set<UUID>) -> [Self] {
        guard let data, let saved = try? JSONDecoder().decode([Self].self, from: data) else { return [] }
        var remaining = available
        return saved.filter { remaining.remove($0.spaceID) != nil }
    }

    /// Preserve the display with the largest overlap. If it disappeared, move
    /// the window onto the main display (first) with the title bar reachable.
    static func visibleFrame(_ frame: NSRect, on screens: [NSRect]) -> NSRect? {
        guard frame.width >= 700, frame.height >= 400, let first = screens.first else { return nil }
        var screen = first
        var best: CGFloat = 0
        for candidate in screens {
            let overlap = candidate.intersection(frame)
            if overlap.width * overlap.height > best {
                screen = candidate
                best = overlap.width * overlap.height
            }
        }
        let width = min(frame.width, screen.width)
        let height = min(frame.height, screen.height)
        return NSRect(x: max(screen.minX, min(frame.minX, screen.maxX - width)),
                      y: max(screen.minY, min(frame.minY, screen.maxY - height)),
                      width: width, height: height)
    }
}

/// Retain the primary workspace for the app's lifetime, even if its presentation
/// closes. Only `open` participates in ownership lookups and window restoration.
@MainActor
final class PCodeWorkspaceWindows: NSObject {
    typealias Controller = PCodeWorkspaceController
    private let defaultsKey = "PCodeWorkspaceWindows.v1"
    private var root: Controller?
    private(set) var open: [Controller] = []
    private var restoring = false
    private var terminating = false

    static func target(for key: NSWindow?, among windows: [NSWindow?]) -> Int? {
        var candidate = key
        while let window = candidate {
            if let index = windows.firstIndex(where: { $0 === window }) { return index }
            candidate = window.sheetParent ?? window.parent
        }
        return windows.indices.first
    }

    var current: Controller? {
        guard !open.isEmpty else { return root }
        return Self.target(for: NSApp.keyWindow, among: open.map(\.window)).map { open[$0] }
    }

    func shared(_ ghostty: Ghostty.App) -> Controller {
        if !open.isEmpty, let current { return current }
        restoring = true
        defer {
            restoring = false
            save()
        }
        let primary: Controller
        if let root {
            primary = root
        } else {
            PCodeWorkspaceMode.warmLoginShellCache()
            PCodeMemoryPressure.shared.start()
            let workspace = PCodeWorkspace(ghostty: ghostty)
            workspace.resources.activePresentations = { [weak self] in
                MainActor.assumeIsolated { self?.open.map(\.workspace) ?? [] }
            }
            primary = Controller(workspace: workspace)
            root = primary
            NotificationCenter.default.addObserver(self, selector: #selector(terminate),
                name: NSApplication.willTerminateNotification, object: nil)
        }
        open = [primary]
        let workspace = primary.workspace
        workspace.startApplicationServices()
        let registry = workspace.browserRegistry
        if !registry.started { registry.start(workspace.browser) }
        let saved = PCodeWorkspaceWindowState.restored(from: UserDefaults.standard.data(forKey: defaultsKey),
                                                       available: Set(registry.spaces.map(\.id)))
        primary.restoreFrame(saved.first?.frame)
        PCodeInspectorState.workspaceWindow = primary.window
        let id = saved.first?.spaceID ?? registry.activeSpaceID
        workspace.activateSpace(id)
        if !workspace.hasRestored { workspace.restore() }
        // Place other windows behind the primary without activating the app
        // (including during an isolated background launch).
        for record in saved.dropFirst() {
            let controller = add(record.spaceID, frame: record.frame, sharing: workspace)
            controller.window?.orderBack(nil)
        }
        registry.selectSpace(id)
        return primary
    }

    private func add(_ id: UUID, frame: NSRect?, sharing root: PCodeWorkspace) -> Controller {
        let workspace = PCodeWorkspace(ghostty: root.ghostty, sharing: root)
        let controller = Controller(workspace: workspace)
        controller.restoreFrame(frame)
        open.append(controller)
        workspace.activateSpace(id)
        return controller
    }

    func openSpace(_ id: UUID, from source: PCodeWorkspace) {
        guard let root, root.workspace.browserRegistry.spaces.contains(where: { $0.id == id }) else { return }
        if let owner = open.first(where: { $0.workspace.activeSpaceID == id }) {
            focus(owner.workspace)
            return
        }
        let frame = source.window?.frame.offsetBy(dx: 24, dy: -24)
        let controller = add(id, frame: frame, sharing: root.workspace)
        focus(controller.workspace)
        save()
    }

    func focus(_ workspace: PCodeWorkspace) {
        guard let controller = open.first(where: { $0.workspace === workspace }) else { return }
        if ProcessInfo.processInfo.environment["PCODE_BACKGROUND_LAUNCH"] != nil && !NSApp.isActive {
            controller.window?.orderBack(nil)
            return
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.attachedSheet?.makeKey()
        NSApp.activate(ignoringOtherApps: true)
    }

    func becameKey(_ controller: Controller) {
        // Backstop for AppKit ordering the retained window front directly.
        if open.isEmpty, controller === root { _ = shared(controller.workspace.ghostty) }
        guard let index = open.firstIndex(where: { $0 === controller }) else { return }
        let previous = open.first
        open.remove(at: index)
        open.insert(controller, at: 0)
        if previous !== controller {
            for workspace in [previous?.workspace, controller.workspace].compactMap({ $0 }) {
                workspace.objectWillChange.send()
                workspace.browser.objectWillChange.send()
            }
        }
        PCodeInspectorState.workspaceWindow = controller.window
        controller.workspace.browserRegistry.selectSpace(controller.workspace.activeSpaceID)
        save()
    }

    func closed(_ controller: Controller) {
        guard !terminating, let index = open.firstIndex(where: { $0 === controller }) else { return }
        // With no windows open, retain the last window as the reopen target.
        if open.count == 1 { save() }
        open.remove(at: index)
        controller.workspace.browser.closeWindows()
        controller.workspace.detachSpacePresentation()
        PCodeInspectorState.workspaceWindow = open.first?.window
        save()
    }

    func save() {
        guard !restoring, !terminating, !open.isEmpty else { return }
        let records = open.map { PCodeWorkspaceWindowState(spaceID: $0.workspace.activeSpaceID, frame: $0.normalFrame) }
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    @objc private func terminate(_ notification: Notification) {
        guard !terminating, let workspace = root?.workspace else { return }
        save()
        terminating = true
        for controller in open {
            controller.workspace.saveSpacePresentation()
            // Return popped-out tabs before the registry writes its final snapshot.
            controller.workspace.browser.closeWindows()
        }
        workspace.browserRegistry.stop()
        for pane in workspace.panes { pane.browserStore.teardown() }
        workspace.browser.teardown()
        workspace.browser.assistant.shutdown()
        workspace.teardownConductor()
    }
}
