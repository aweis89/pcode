import AppKit

// Upstream Ghostty's terminal window classes, which Pcode doesn't build.
//
// The vendored surface layer (app/macos/Ghostty) still casts to these
// (`window.windowController as? BaseTerminalController`, `window as?
// TerminalWindow`) to reach upstream's terminal windows. Nothing creates one
// here, so every such cast fails and the branch is skipped, as it was when
// Pcode's workspace window replaced upstream's windows inside upstream's app.
// Declaring them keeps the vendored files unedited, so upstream bumps merge
// cleanly. Members exist only for those call sites to compile.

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

final class TerminalController: BaseTerminalController {
    func resizeWindow(_ surfaceView: Ghostty.SurfaceView, to size: NSSize) -> Bool { false }
}

class TerminalWindow: NSWindow {
    func isTabBar(_ controller: NSTitlebarAccessoryViewController) -> Bool { false }
}

final class HiddenTitlebarTerminalWindow: TerminalWindow {}

enum TerminalRestoreError: Error {
    case delegateInvalid
    case identifierUnknown
    case stateDecodeFailed
    case windowDidNotLoad
}
