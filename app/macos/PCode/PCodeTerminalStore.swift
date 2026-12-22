import AppKit
import Combine

/// One window's shell terminals: the tabs in a session's drawer or the Terminal space, and
/// which session's terminal stays in that space. The space itself is window layout, so the
/// workspace keeps it, along with which pane the terminal belongs to.
final class PCodeTerminalStore: ObservableObject {
    /// The pane whose terminal the Terminal space keeps; nil follows the selected session.
    @Published var pinnedID: UUID? {
        didSet { pinChanged() }
    }
    var pinChanged: () -> Void = {}
    /// A different shell is on screen, so what counts as occluded has changed.
    var shownTabChanged: () -> Void = {}
    /// The pane's last shell went away, and whether it had the keyboard.
    var lastTabClosed: (_ pane: PCodeSessionPane, _ hadFocus: Bool) -> Void = { _, _ in }
    private let ghostty: Ghostty.App

    init(ghostty: Ghostty.App) {
        self.ghostty = ghostty
    }

    func ensureShell(for pane: PCodeSessionPane) {
        if pane.shells.isEmpty, let shell = makeShell(for: pane, directory: pane.directory) {
            pane.addShell(shell)
        }
    }

    /// Open another shell tab in the active shell's directory and focus it.
    func newShellTab(for pane: PCodeSessionPane) {
        let directory = PCodeShellDrawerLayout.effectivePath(pwd: pane.shell?.pwd, fallback: pane.directory)
        guard let shell = makeShell(for: pane, directory: directory) else { return }
        pane.addShell(shell)
        shownTabChanged()
        DispatchQueue.main.async { Ghostty.moveFocus(to: shell) }
    }

    func selectShellTab(_ shell: Ghostty.SurfaceView, for pane: PCodeSessionPane) {
        guard let index = pane.shells.firstIndex(where: { $0 === shell }) else { return }
        pane.selectShell(at: index)
        shownTabChanged()
        if let shell = pane.shell {
            DispatchQueue.main.async { Ghostty.moveFocus(to: shell) }
        }
    }

    /// Close one shell tab, asking first if a process is still running in it.
    func closeShellTab(_ shell: Ghostty.SurfaceView) {
        guard let surface = shell.surface else { return }
        ghostty.requestClose(surface: surface)
    }

    private func makeShell(for pane: PCodeSessionPane, directory: String) -> Ghostty.SurfaceView? {
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = directory
        let profile = MainActor.assumeIsolated {
            PCodeBrowserSettingsStore.shared.defaultProfile(forProject: pane.projectPath)
        }
        let enableShims = MainActor.assumeIsolated {
            PCodeBrowserSettingsStore.shared.isTerminalOpenRoutingEnabled
        }
        var existingForShell = ProcessInfo.processInfo.environment
        let profileBrowser = PCodeProfileStore.shellVisibleBrowser(forProfileID: profile.id)
        if let profileBrowser,
           (existingForShell["BROWSER"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            existingForShell["BROWSER"] = profileBrowser
            config.environmentVariables["BROWSER"] = profileBrowser
        }
        let openURLEnv = PCodeOpenURLServer.terminalEnvironment(
            projectPath: pane.projectPath,
            profileID: profile.id,
            profileName: profile.name,
            paneID: pane.id,
            hostID: pane.composer.hostID ?? pane.launchHostID,
            socketPath: PCodeOpenURLServer.shared.socketPath,
            enableShims: enableShims,
            pcodeBinaryPath: PCodeWorkspaceMode.cachedCommandPath,
            existingEnv: existingForShell,
            prependPath: false
        )
        for (key, value) in openURLEnv {
            config.environmentVariables[key] = value
        }
        guard let app = ghostty.app else { return nil }
        let shell = Ghostty.SurfaceView(app, baseConfig: config)
        PCode.applyColorScheme(to: shell)
        applyCurrentFontSize(to: shell)
        return shell
    }

    /// Apply the current `PCodeTypography.shared` delta (relative to `defaultSize`) to a newly created surface.
    private func applyCurrentFontSize(to view: Ghostty.SurfaceView) {
        guard let surface = view.surface else { return }
        let delta = Int((PCodeTypography.shared.size - PCodeTypography.defaultSize).rounded())
        if delta > 0 {
            ghostty.changeFontSize(surface: surface, .increase(delta))
        } else if delta < 0 {
            ghostty.changeFontSize(surface: surface, .decrease(-delta))
        }
    }

    /// Ghostty asked to close `view`, a shell tab of `pane`: ask first if a process is
    /// still running in it.
    func surfaceClosed(_ view: Ghostty.SurfaceView, in pane: PCodeSessionPane, processAlive: Bool) {
        // A background tab has no window, so fall back to the key window for the sheet.
        if processAlive, let window = view.window ?? pane.shell?.window ?? NSApp.keyWindow {
            let alert = NSAlert()
            alert.messageText = "Close this terminal tab?"
            alert.informativeText = "A process is still running in it."
            alert.addButton(withTitle: "Close")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self, weak pane] response in
                guard response == .alertFirstButtonReturn, let self, let pane,
                      pane.shells.contains(where: { $0 === view }) else { return }
                self.removeShellTab(view, from: pane)
            }
            return
        }
        removeShellTab(view, from: pane)
    }

    private func removeShellTab(_ view: Ghostty.SurfaceView, from pane: PCodeSessionPane) {
        let responder = view.window?.firstResponder as? NSView
        let hadFocus = responder === view || responder?.isDescendant(of: view) == true
        pane.removeShell(view)
        view.freeSurface()
        if let next = pane.shell {
            // Other tabs remain: show the neighbour and keep focus in the terminal.
            shownTabChanged()
            if hadFocus { DispatchQueue.main.async { Ghostty.moveFocus(to: next) } }
            return
        }
        lastTabClosed(pane, hadFocus)
    }
}
