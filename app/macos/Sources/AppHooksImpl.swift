import AppKit
import SwiftUI

/// pcode's side of `AppHooks`: every patched upstream file reaches
/// pcode's code through here.
final class AppHooksImpl: NSObject, AppHooks {
    // MARK: App

    var appDisplayName: String { "Pcode" }

    func applicationWillFinishLaunching() {
        HangWatchdog.shared.start()
        MainActor.assumeIsolated {
            SystemURLHandler.shared.install()
            GlobalHotkeys.shared.start()
            DictationHoldKeyMonitor.shared.start()
            DictationLog.shared.startExpiry()
            VirtualDisplayProvider.install()
        }
    }

    /// As the default browser Pcode is also macOS's handler for HTML files,
    /// which upstream would offer to execute. Pass them to the next browser.
    func openDocument(_ path: String) -> Bool {
        guard SystemURLHandler.isHTMLDocument(path) else { return false }
        SystemURLHandler.openInOtherBrowser(URL(fileURLWithPath: path))
        return true
    }

    func configureMainMenu(_ menu: NSMenu) {
        AppMenu.configureMainMenu(menu)
        // Start Keep Awake unconditionally on launch so it restores in non-workspace mode too.
        MainActor.assumeIsolated {
            KeepAwake.shared.start()
            // Before any window exists, so its event monitor is the app's first.
            if WorkspaceMode.enabled { QuickKeys.shared.install() }
        }
    }

    func configureDockMenu(_ menu: NSMenu) {
        AppMenu.configureDockMenu(menu)
    }

    func configureSurfaceContextMenu(_ menu: NSMenu) {
        AppMenu.configureSurfaceContextMenu(menu)
    }

    func showAbout() -> Bool {
        MainActor.assumeIsolated { AboutController.shared.show() }
        return true
    }

    func showSettings() -> Bool {
        if Thread.isMainThread {
            MainActor.assumeIsolated { SettingsController.shared.show() }
        } else {
            DispatchQueue.main.async {
                SettingsController.shared.show()
            }
        }
        return true
    }

    func showHelp() -> Bool {
        if let url = URL(string: "https://aweis89.github.io/pcode/") {
            DispatchQueue.main.async { WebLinks().open(url) }
        }
        return true
    }

    var configOverrideFilePath: String? {
        Typography.shared.syncGhosttyOverrideFile()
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
        // At launch (and harmlessly on reopen): reopen the socket the user left on
        // and restore any Keep Awake sleep assertion.
        MainActor.assumeIsolated {
            ModelAccess.shared.apply()
            KeepAwake.shared.start()
            OpenURLServer.shared.startIfNeeded()
        }
        WorkspaceController.show(ghostty)
        // Links macOS handed over before the workspace existed (a cold launch by a link).
        MainActor.assumeIsolated { SystemURLHandler.shared.flushPending() }
    }

    func newSession(_ ghostty: Ghostty.App) {
        WorkspaceController.shared(ghostty).workspace.newSession()
    }

    func newWindow(_ ghostty: Ghostty.App) {
        // Bring the window back; start a session only if it was already up or
        // has sessions, so reopening a closed empty window doesn't add one.
        let controller = WorkspaceController.shared(ghostty)
        let wasVisible = controller.window?.isVisible == true
        if wasVisible || !controller.workspace.panes.isEmpty || !controller.workspace.dormant.isEmpty {
            controller.workspace.newSession()
        }
        WorkspaceController.show(ghostty)
    }

    // AppKit calls this on the main thread.
    func restart() {
        MainActor.assumeIsolated {
            Restart.begin(workspace: WorkspaceController.existing?.workspace)
        }
    }

    // MARK: Window actions

    func keyboardOverlay(in window: NSWindow?) -> Ghostty.SurfaceView? {
        PCode.keyboardOverlay(in: window)
    }

    // MARK: Surfaces

    func pane(forOverlay view: Ghostty.SurfaceView) -> Ghostty.SurfaceView? {
        view.isPCodeOverlay ? view.pcodeOwner?.surfaceView : nil
    }

    /// A text file clicked in a terminal opens in the active session's inspector
    /// editor, as transcript links do; anything else goes to upstream's opener.
    func openLocalFile(_ url: URL, from view: Ghostty.SurfaceView) -> Bool {
        let surface = pane(forOverlay: view) ?? view
        guard let target = ExternalEditor.inspectorFileTarget(for: url),
              ExternalEditor.canOpenInInspectorFiles(atPath: target.path)
        else { return false }
        return MainActor.assumeIsolated {
            guard let root = WorkspaceController.existing?.workspace,
                  let workspace = root.presentation(forTerminal: surface),
                  let pane = workspace.selectedPane
            else {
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

    /// A web link clicked in a terminal opens in Pcode Browser when Open Links In is
    /// Pcode Browser, using the active session if one is selected or the terminal's project/Space profile.
    func openWebLink(_ url: URL, from view: Ghostty.SurfaceView) -> Bool {
        let surface = pane(forOverlay: view) ?? view
        return MainActor.assumeIsolated {
            guard BrowserSettingsStore.shared.opensWebLinksInPcode,
                  BrowserLinkTarget.isWebLink(url),
                  let root = WorkspaceController.existing?.workspace,
                  let workspace = root.presentation(forTerminal: surface)
            else { return false }
            let tab = workspace.terminals.tab(for: surface)
            // Read the keys now: by the deferred open they may be up.
            let disposition = LinkDisposition.forClick(NSEvent.modifierFlags, inTerminal: true)
            // Called with the renderer mutex held, as `openLocalFile` is. Already
            // claimed, so the deferred open must not re-check the setting and drop it.
            DispatchQueue.main.async {
                if let pane = workspace.selectedPane, workspace.panes.contains(where: { $0 === pane }) {
                    if !pane.openWebLink(url, checkSetting: false, disposition: disposition) {
                        NSWorkspace.shared.open(url)
                    }
                } else {
                    let profile = BrowserSettingsStore.shared.profileForLink(
                        projectPath: tab?.projectPath, spaceProfileID: workspace.activeSpace.profileID)
                    if workspace.browser.openExternalWebLink(url, profileID: profile.id, activate: disposition != .background) == nil {
                        NSWorkspace.shared.open(url)
                    }
                }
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
        view.isPCodeOverlay
    }

    func ignoresMouse(_ view: Ghostty.SurfaceView) -> Bool { view.pcodeIgnoresMouse }

    func allowsMouseFocus(_ view: Ghostty.SurfaceView) -> Bool { view.pcodeAllowsMouseFocus }

    func didBecomeFirstResponder(_ view: Ghostty.SurfaceView) { view.pcodeDidFocus() }

    func restorableSession(_ view: Ghostty.SurfaceView) -> String? { view.pcodeSession }

    func resumeInput(session: String?) -> String? {
        Ghostty.SurfaceView.pcodeResumeInput(session)
    }

    // MARK: SwiftUI

    func surfaceContent(_ view: Ghostty.SurfaceView, isSplit: Bool) -> AnyView {
        AnyView(DrawerSurface(surfaceView: view, drawer: view.pcodeDrawer, isSplit: isSplit))
    }

    func surfaceOverlay(_ view: Ghostty.SurfaceView) -> AnyView {
        AnyView(SurfaceOverlay(surfaceView: view))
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
                    SettingsController.shared.hide()
                } else {
                    SettingsController.shared.show(tab: args["tab"] as? String)
                }
                return SettingsController.shared.window?.isVisible ?? false
            }
            finish(["visible": visible])
        case "menus":
            finish(["main": NSApp.mainMenu.map(AppMenu.dumpMenu) ?? []])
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
        guard let controller = DebugCommands.terminalWindows().compactMap({ $0.windowController as? WorkspaceController }).first else {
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
        let info: SessionInfo?
        if let id = args["session"] as? String {
            info = workspace.resources.sessionHistory.allHistory.first { $0.id == id || $0.id.hasPrefix(id) }
        } else {
            let openIDs = Set(workspace.panes.compactMap(\.sessionID))
            info = workspace.resources.sessionHistory.allHistory.first { !openIDs.contains($0.id) } ?? workspace.resources.sessionHistory.allHistory.first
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
        guard let controller = DebugCommands.terminalWindows().compactMap({ $0.windowController as? WorkspaceController }).first,
              let pane = controller.workspace.selectedPane
        else {
            throw DebugCommands.Failure("no selected workspace pane")
        }
        let params = (args["params"] as? [String: Any]) ?? [:]
        MainActor.assumeIsolated {
            if action == "live_open" || action == "live_request" {
                guard let run = pane.composer.onBrowserAction else { return finish(["ok": false]) }
                return run(action, params, finish)
            }
            if action == "live_choose", let index = params["index"] as? Int, let x = params["x"] as? Double, let y = params["y"] as? Double {
                pane.liveBrowser?.choose(index, at: CGPoint(x: x, y: y))
                return finish(["ok": true])
            }
            if action == "live_pick" {
                pane.liveBrowser?.togglePicking()
                return finish(["ok": true])
            }
            if action == "live_logins" {
                switch params["do"] as? String {
                case "forget": pane.liveBrowser?.forgetLogins()
                case "ask": pane.liveBrowser?.askToSaveLogins()
                default: pane.liveBrowser?.saveLogins()
                }
                return finish(["ok": true])
            }
            if action == "live_state" { return finish(pane.liveBrowser?.debugState ?? ["ok": false]) }
            if ["open", "navigate", "screenshot", "resize_viewport"].contains(action) {
                controller.workspace.openBrowser(for: pane)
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
        guard let controller = DebugCommands.terminalWindows().compactMap({ $0.windowController as? WorkspaceController }).first else {
            throw DebugCommands.Failure("no workspace window")
        }
        let workspace = controller.workspace
        let totalWidth = controller.window?.contentLayoutRect.width ?? 0
        if (args["reset"] as? Bool) == true {
            workspace.resetSidebarWidth()
        }
        if let width = args["width"] as? Double {
            workspace.sidebarWidth = SidebarLayout.clampedWidth(CGFloat(width), totalWidth: totalWidth)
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
           let mode = SidebarSortMode(rawValue: rawSort) {
            workspace.sidebarList.setSortMode(mode)
        }
        if let rawGroup = args["group_mode"] as? String,
           let mode = SidebarGroupMode(rawValue: rawGroup) {
            workspace.sidebarList.setGroupMode(mode)
        }
        finish([
            "width": Double(workspace.sidebarWidth),
            "effective_width": Double(workspace.effectiveSidebarWidth(in: totalWidth)),
            "auto_hide": workspace.sidebar.autoHide,
            "revealed": workspace.sidebar.revealed,
            "sort_mode": workspace.sidebarList.sortMode.rawValue,
            "group_mode": workspace.sidebarList.groupMode.rawValue,
        ])
    }
}
