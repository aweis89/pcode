import AppKit
import SwiftUI

/// pcode's side of `PCodeAppHooks`: every patched upstream file reaches
/// pcode's code through here.
final class PCodeAppHooksImpl: NSObject, PCodeAppHooks {
    // MARK: App

    private static let isVaultLab = Bundle.main.bundleIdentifier?.hasPrefix("com.pcode.terminal.bitwarden-lab-") == true

    var appDisplayName: String { Self.isVaultLab ? "Bitwarden Lab" : "Pcode" }

    var replacesTerminalWindows: Bool { Self.isVaultLab || PCodeWorkspaceMode.enabled }

    func applicationWillFinishLaunching() {
        guard !Self.isVaultLab else { return }
        MainActor.assumeIsolated { PCodeSystemURLHandler.shared.install() }
    }

    /// As the default browser Pcode is also macOS's handler for HTML files,
    /// which upstream would offer to execute. Pass them to the next browser.
    func openDocument(_ path: String) -> Bool {
        guard PCodeSystemURLHandler.isHTMLDocument(path) else { return false }
        PCodeSystemURLHandler.openInOtherBrowser(URL(fileURLWithPath: path))
        return true
    }

    func configureMainMenu(_ menu: NSMenu) {
        if Self.isVaultLab {
            menu.removeAllItems()
            let app = NSMenu()
            app.addItem(withTitle: "Quit Bitwarden Lab", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            let item = NSMenuItem()
            item.submenu = app
            menu.addItem(item)
            let edit = NSMenu(title: "Edit")
            edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
            edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
            edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
            let editItem = NSMenuItem()
            editItem.submenu = edit
            menu.addItem(editItem)
            return
        }
        PCodeMenu.configureMainMenu(menu)
        // Start Keep Awake unconditionally on launch so it restores in non-workspace mode too.
        MainActor.assumeIsolated { PCodeKeepAwake.shared.start() }
    }

    func configureDockMenu(_ menu: NSMenu) {
        guard !Self.isVaultLab else { return }
        PCodeMenu.configureDockMenu(menu)
    }

    func configureSurfaceContextMenu(_ menu: NSMenu) {
        PCodeMenu.configureSurfaceContextMenu(menu)
    }

    func showAbout() -> Bool {
        MainActor.assumeIsolated { PCodeAboutController.shared.show() }
        return true
    }

    func showSettings() -> Bool {
        if Self.isVaultLab { return true }
        if Thread.isMainThread {
            MainActor.assumeIsolated { PCodeSettingsController.shared.show() }
        } else {
            DispatchQueue.main.async {
                PCodeSettingsController.shared.show()
            }
        }
        return true
    }

    func showHelp() -> Bool {
        if let url = URL(string: "https://aweis89.github.io/pcode/") {
            _ = NSWorkspace.shared.open(url)
        }
        return true
    }

    var configOverrideFilePath: String? {
        guard replacesTerminalWindows else { return nil }
        return PCodeTypography.shared.syncGhosttyOverrideFile()
    }

    var enablesAutoFillHeuristicController: Bool {
        Self.enablesAutoFillHeuristicController(for: ProcessInfo.processInfo.operatingSystemVersion)
    }

    /// Re-enable macOS's AutoFill heuristic controller except on macOS 26.0.0,
    /// where upstream Ghostty hit the RC1 terminal CPU spike.
    static func enablesAutoFillHeuristicController(for version: OperatingSystemVersion) -> Bool {
        !(version.majorVersion == 26 && version.minorVersion == 0 && version.patchVersion == 0)
    }

    func showWorkspace(_ ghostty: Ghostty.App) {
        if Self.isVaultLab {
            #if DEBUG
            if #available(macOS 15.4, *) { MainActor.assumeIsolated { PCodeBitwardenLab.show() } }
            #endif
            return
        }
        // At launch (and harmlessly on reopen): reopen the socket the user left on
        // and restore any Keep Awake sleep assertion.
        MainActor.assumeIsolated {
            PCodeModelAccess.shared.apply()
            PCodeKeepAwake.shared.start()
            PCodeOpenURLServer.shared.startIfNeeded()
        }
        PCodeWorkspaceController.show(ghostty)
        // Links macOS handed over before the workspace existed (a cold launch by a link).
        MainActor.assumeIsolated { PCodeSystemURLHandler.shared.flushPending() }
    }

    func newSession(_ ghostty: Ghostty.App) {
        if Self.isVaultLab { showWorkspace(ghostty); return }
        PCodeWorkspaceController.shared(ghostty).workspace.newSession()
    }

    func newWindow(_ ghostty: Ghostty.App) {
        if Self.isVaultLab { showWorkspace(ghostty); return }
        // Bring the window back; start a session only if it was already up or
        // has sessions, so reopening a closed empty window doesn't add one.
        let controller = PCodeWorkspaceController.shared(ghostty)
        let wasVisible = controller.window?.isVisible == true
        if wasVisible || !controller.workspace.panes.isEmpty || !controller.workspace.dormant.isEmpty {
            controller.workspace.newSession()
        }
        PCodeWorkspaceController.show(ghostty)
    }

    // AppKit calls both on the main thread.
    var terminatesImmediately: Bool { MainActor.assumeIsolated { PCodeRestart.terminating } }

    func restart() {
        MainActor.assumeIsolated {
            PCodeRestart.begin(workspace: PCodeWorkspaceController.existing?.workspace)
        }
    }

    // MARK: Window actions

    func cancelKeyboardPicker(in window: NSWindow?) -> Bool {
        guard let picker = PCode.keyboardPicker(in: window) else { return false }
        picker.cancel()
        return true
    }

    func hasKeyboardPicker(in window: NSWindow?) -> Bool {
        PCode.keyboardPicker(in: window) != nil
    }

    func keyboardOverlay(in window: NSWindow?) -> Ghostty.SurfaceView? {
        PCode.keyboardOverlay(in: window)
    }

    // MARK: Surfaces

    func pane(forOverlay view: Ghostty.SurfaceView) -> Ghostty.SurfaceView? {
        view.isPCodeOverlay ? view.pcodeOwner?.surfaceView : nil
    }

    /// A text file clicked in a pane's terminal opens in that pane's inspector
    /// editor, as transcript links do; anything else goes to upstream's opener.
    func openLocalFile(_ url: URL, from view: Ghostty.SurfaceView) -> Bool {
        let surface = pane(forOverlay: view) ?? view
        guard let target = PCodeExternalEditor.inspectorFileTarget(for: url),
              PCodeExternalEditor.canOpenInInspectorFiles(atPath: target.path)
        else { return false }
        return MainActor.assumeIsolated {
            guard let pane = PCodeWorkspaceController.existing?.workspace.pane(for: surface) else {
                return false
            }
            // The core calls this with the renderer mutex held (see `UntrustedURLAlert`):
            // open on the next main-loop turn so the layout change can't reenter it.
            DispatchQueue.main.async {
                pane.openFileInInspector(path: target.path, line: target.startLine, endLine: target.endLine)
            }
            return true
        }
    }

    /// A web link clicked in a pane's terminal opens in that pane's browser when
    /// Open Links In is Pcode Browser, as transcript links do.
    func openWebLink(_ url: URL, from view: Ghostty.SurfaceView) -> Bool {
        let surface = pane(forOverlay: view) ?? view
        return MainActor.assumeIsolated {
            guard PCodeBrowserSettingsStore.shared.opensWebLinksInPcode,
                  PCodeBrowserLinkTarget.isWebLink(url),
                  let workspace = PCodeWorkspaceController.existing?.workspace,
                  let pane = workspace.pane(for: surface),
                  workspace.panes.contains(where: { $0 === pane })
            else { return false }
            // Called with the renderer mutex held, as `openLocalFile` is. Already
            // claimed, so the deferred open must not re-check the setting and drop it.
            DispatchQueue.main.async {
                if !pane.openWebLink(url, checkSetting: false) { NSWorkspace.shared.open(url) }
            }
            return true
        }
    }

    func handleEvent(_ payload: String, from view: Ghostty.SurfaceView) {
        view.pcodeEvent(payload)
    }

    func windowSurface(for view: Ghostty.SurfaceView) -> Ghostty.SurfaceView {
        view.pcodeWindowSurface
    }

    func suppressesResizeOverlay(_ view: Ghostty.SurfaceView) -> Bool {
        view.isPCodeOverlay || view.pcodeIsSessionPane
    }

    func clickableHeight(_ view: Ghostty.SurfaceView) -> CGFloat? {
        view.pcodeDockVisibleHeight
    }

    // No-op since panes run on one surface (no dock handoff); removing the
    // hook from PCodeHooks is pending, `dev/native-app-plan.md` step 7.
    func clicksThroughOnFocus(_ view: Ghostty.SurfaceView) -> Bool {
        false
    }

    func ignoresMouse(_ view: Ghostty.SurfaceView) -> Bool { view.pcodeIgnoresMouse }

    func allowsMouseFocus(_ view: Ghostty.SurfaceView) -> Bool { view.pcodeAllowsMouseFocus }

    func didBecomeFirstResponder(_ view: Ghostty.SurfaceView) { view.pcodeDidFocus() }

    // No-op for the same reason as `clicksThroughOnFocus` (plan step 7).
    func didMouseUp(_ view: Ghostty.SurfaceView) {}

    func willKeyDown(_ view: Ghostty.SurfaceView, _ event: NSEvent) { view.pcodeWillKeyDown(event) }

    func restorableSession(_ view: Ghostty.SurfaceView) -> String? { view.pcodeSession }

    func resumeInput(session: String?) -> String? {
        Ghostty.SurfaceView.pcodeResumeInput(session)
    }

    // MARK: SwiftUI

    func surfaceContent(_ view: Ghostty.SurfaceView, isSplit: Bool) -> AnyView {
        AnyView(PCodeDockedSurface(surfaceView: view, dock: view.pcodeDock, isSplit: isSplit))
    }

    func surfaceOverlay(_ view: Ghostty.SurfaceView) -> AnyView {
        // Workspace session panes mount their completion, toast and popup layers
        // at pane level in `PCodeSessionPaneView` so they span the full pane even
        // when the terminal surface is sized to the editor card.
        if view.pcodeIsSessionPane {
            return AnyView(EmptyView())
        }
        return AnyView(PCodeSurfaceOverlay(surfaceView: view))
    }

    // MARK: Debug socket

    func debugCommand(
        _ cmd: String,
        _ args: [String: Any],
        _ finish: @escaping DebugCommands.Reply
    ) throws -> Bool {
        switch cmd {
        case "peek": try Self.peekSession(args, finish)
        case "sidebar": try Self.sidebarCommand(args, finish)
        case "settings":
            let action = (args["action"] as? String) ?? "show"
            let visible: Bool = MainActor.assumeIsolated {
                if action == "hide" {
                    PCodeSettingsController.shared.hide()
                } else {
                    PCodeSettingsController.shared.show(tab: args["tab"] as? String)
                }
                return PCodeSettingsController.shared.window?.isVisible ?? false
            }
            finish(["visible": visible])
        case "menus":
            finish(["main": NSApp.mainMenu.map(PCodeMenu.dumpMenu) ?? []])
        case "browser": try Self.browserCommand(args, finish)
        default: return false
        }
        return true
    }

    func debugInfo(_ view: Ghostty.SurfaceView) -> [String: Any] {
        guard view.isPCodeOverlay else { return [:] }
        var info: [String: Any] = [
            "overlay": view.pcodeOwner.map { String(describing: type(of: $0)) } ?? "orphaned",
        ]
        if let pane = view.pcodeOwner?.surfaceView { info["overlay_of"] = DebugCommands.shortID(pane) }
        return info
    }

    private static func peekSession(_ args: [String: Any], _ finish: @escaping ([String: Any]) -> Void) throws {
        guard let controller = DebugCommands.terminalWindows().compactMap({ $0.windowController as? PCodeWorkspaceController }).first else {
            throw DebugCommands.Failure("no workspace window")
        }
        let workspace = controller.workspace
        if (args["dismiss"] as? Bool) == true {
            workspace.peek.dismiss()
            finish(["showing": false])
            return
        }
        if (args["open"] as? Bool) == true {
            guard let pane = workspace.panes.first(where: { $0.id != workspace.selected }) else {
                throw DebugCommands.Failure("no non-selected open pane")
            }
            let target = workspace.peekTarget(for: pane)
            workspace.peek.peekFromMenu(target)
            finish(["showing": true, "live": true, "title": target.title])
            return
        }
        let info: PCodeSessionInfo?
        if let id = args["session"] as? String {
            info = workspace.allHistory.first { $0.id == id || $0.id.hasPrefix(id) }
        } else {
            let openIDs = Set(workspace.panes.compactMap(\.sessionID))
            info = workspace.allHistory.first { !openIDs.contains($0.id) } ?? workspace.allHistory.first
        }
        guard let info else { throw DebugCommands.Failure("no session to peek") }
        workspace.peek.peekFromMenu(workspace.peekTarget(for: info))
        finish([
            "showing": true,
            "live": false,
            "session": info.id,
            "title": info.label,
        ])
    }

    /// Runs one agent browser action on the selected pane's browser, as the agent's host would,
    /// to test the agent overlay without a model: `{"cmd": "browser", "action": "click",
    /// "params": {"ref": "@e1"}}`, replying once the action returns. Only on a socket opened by
    /// `GHOSTTY_DEBUG_SOCKET` (an isolated test build), never the user's Model Access socket.
    private static func browserCommand(_ args: [String: Any], _ finish: @escaping ([String: Any]) -> Void) throws {
        // The socket answering must be the environment's: if that one failed to bind, a Model
        // Access socket opened later must not gain this command.
        guard DebugSocket.shared?.fromEnvironment == true else {
            throw DebugCommands.Failure("browser needs a socket opened by GHOSTTY_DEBUG_SOCKET")
        }
        guard let action = args["action"] as? String, !action.isEmpty else {
            throw DebugCommands.Failure("browser needs an action")
        }
        guard let controller = DebugCommands.terminalWindows().compactMap({ $0.windowController as? PCodeWorkspaceController }).first,
              let pane = controller.workspace.selectedPane
        else {
            throw DebugCommands.Failure("no selected workspace pane")
        }
        let params = (args["params"] as? [String: Any]) ?? [:]
        MainActor.assumeIsolated {
            if ["open", "navigate", "screenshot", "resize_viewport"].contains(action) {
                pane.inspectorState.openBrowser()
            }
            let store = pane.browserStore
            Task { @MainActor in
                var result = await store.performRPCAction(action, params: params)
                // A screenshot goes to a file rather than down the socket.
                if let base64 = result.removeValue(forKey: "png_base64") as? String, let png = Data(base64Encoded: base64) {
                    let file = FileManager.default.temporaryDirectory
                        .appendingPathComponent("pcode-browser-\(UUID().uuidString).png")
                    try? png.write(to: file)
                    result["png_path"] = file.path
                }
                finish(result)
            }
        }
    }

    private static func sidebarCommand(_ args: [String: Any], _ finish: @escaping ([String: Any]) -> Void) throws {
        guard let controller = DebugCommands.terminalWindows().compactMap({ $0.windowController as? PCodeWorkspaceController }).first else {
            throw DebugCommands.Failure("no workspace window")
        }
        let workspace = controller.workspace
        let totalWidth = controller.window?.contentLayoutRect.width ?? 0
        if (args["reset"] as? Bool) == true {
            workspace.resetSidebarWidth()
        }
        if let width = args["width"] as? Double {
            workspace.sidebarWidth = PCodeSidebarLayout.clampedWidth(CGFloat(width), totalWidth: totalWidth)
        }
        if let autoHide = args["auto_hide"] as? Bool {
            if autoHide != workspace.sidebar.autoHide {
                workspace.sidebar.toggleAutoHide()
            }
        }
        if let revealed = args["revealed"] as? Bool, workspace.sidebar.autoHide {
            workspace.sidebar.revealed = revealed
        }
        if let rawSort = args["sort_mode"] as? String,
           let mode = PCodeSidebarSortMode(rawValue: rawSort) {
            workspace.setSidebarSortMode(mode)
        }
        if let rawGroup = args["group_mode"] as? String,
           let mode = PCodeSidebarGroupMode(rawValue: rawGroup) {
            workspace.setSidebarGroupMode(mode)
        }
        finish([
            "width": Double(workspace.sidebarWidth),
            "effective_width": Double(workspace.effectiveSidebarWidth(in: totalWidth)),
            "auto_hide": workspace.sidebar.autoHide,
            "revealed": workspace.sidebar.revealed,
            "sort_mode": workspace.sidebarSortMode.rawValue,
            "group_mode": workspace.sidebarGroupMode.rawValue,
        ])
    }
}
