import AppKit
import OSLog
import GhosttyKit
// Stand-ins for the upstream app shell (AppDelegate, terminal window
// controllers) that the vendored surface layer names. In a real port each
// call site becomes a delegate call or is deleted.
class TerminalWindow: NSWindow { func isTabBar(_ c: NSTitlebarAccessoryViewController) -> Bool { false } }
class HiddenTitlebarTerminalWindow: TerminalWindow {}
enum TerminalRestoreError: Error { case delegateInvalid, identifierUnknown, stateDecodeFailed, windowDidNotLoad }
class BaseTerminalController: NSWindowController {
    var surfaceTree = SplitTree<Ghostty.SurfaceView>()
    var focusedSurface: Ghostty.SurfaceView?
    var commandPaletteIsShowing = false
    var focusFollowsMouse = false
    var titleOverride: String?
    func toggleBackgroundOpacity() {}
    func promptTabTitle() {}
    @objc func changeTabTitle(_ sender: Any?) {}
}
class TerminalController: BaseTerminalController { func resizeWindow(_ v: Ghostty.SurfaceView, to: NSSize) -> Bool { false } }
class AppDelegate: NSObject, NSApplicationDelegate {
    static let logger = Logger(subsystem: "spike", category: "app")
    let ghostty = Ghostty.App()
    let undoManager = UndoManager()
    func checkForUpdates(_ sender: Any?) {}
    func closeAllWindows(_ sender: Any?) {}
    func toggleVisibility(_ sender: Any?) {}
    func toggleQuickTerminal(_ sender: Any?) {}
    func syncFloatOnTopMenu(_ window: NSWindow) {}
    func setSecureInput(_ mode: Ghostty.SetSecureInput) {}
    enum Appearance { case system, light, dark }
    func setAppearance(_ a: Appearance?) {}
    func performGhosttyBindingMenuKeyEquivalent(with event: NSEvent) -> Bool { false }
}
