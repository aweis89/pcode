import AppKit
import SwiftUI

/// Upstream Ghostty's whole coupling to pcode's app code.
///
/// The upstream Swift vendored in `app/macos/Ghostty` (and the app delegate in
/// `app/macos/App`, which started as upstream's) call `PCodeHooks.shared` and
/// nothing else of pcode's, so pcode's edits there stay small and upstream
/// bumps merge cleanly. A new entry point into a vendored file is a new hook
/// here, its implementation in `PCodeAppHooksImpl`, and a one-line call site.
/// There are no default implementations on purpose: a mistyped signature in
/// the implementation is then a compile error, not a hook that never runs.
protocol PCodeAppHooks: AnyObject {
    // MARK: App

    /// pcode's workspace window replaces Ghostty's terminal windows, tabs and
    /// splits (and their state restoration).
    var replacesTerminalWindows: Bool { get }

    /// End of `applicationWillFinishLaunching`: the last point to install Apple
    /// event handlers that must catch the event that launched the app.
    func applicationWillFinishLaunching()

    /// A file Finder or `open` asked the app to open; return true if handled
    /// instead of upstream's open-a-terminal-there / run-it.
    func openDocument(_ path: String) -> Bool

    /// Show the workspace window: at launch, and on reopen with no windows.
    func showWorkspace(_ ghostty: Ghostty.App)

    /// A new tab or window was asked for by a keybinding or the app.
    func newSession(_ ghostty: Ghostty.App)

    /// File > New Window.
    func newWindow(_ ghostty: Ghostty.App)

    /// Quit without asking: a restart already confirmed and is relaunching.
    var terminatesImmediately: Bool { get }

    /// App menu > Restart.
    func restart()

    /// User-facing application name for alerts and help text (upstream: `"Ghostty"`).
    var appDisplayName: String { get }

    /// Rebrand or prune the main menu bar once at launch.
    func configureMainMenu(_ menu: NSMenu)

    /// Rebrand or prune the Dock right-click menu when it is rebuilt.
    func configureDockMenu(_ menu: NSMenu)

    /// Rebrand or prune a terminal surface's right-click context menu.
    func configureSurfaceContextMenu(_ menu: NSMenu)

    /// App menu > About; return true if handled instead of upstream's panel.
    func showAbout() -> Bool

    /// App menu > Settings / open_config; return true if handled instead of opening Ghostty's config file.
    func showSettings() -> Bool

    /// Help menu > Help; return true if handled instead of upstream's docs URL.
    func showHelp() -> Bool

    /// Optional Ghostty config file loaded after user config and before finalization
    /// so Pcode.app can keep terminal typography aligned with its own settings.
    var configOverrideFilePath: String? { get }

    /// Keep macOS's AutoFill heuristic controller enabled so browser web views can
    /// receive Messages/Mail one-time-code AutoFill (while `Ghostty-Info.plist`'s
    /// `NSAutoFillRequiresTextContentTypeForOneTimeCodeOnMac` keeps it off
    /// non-browser views).
    var enablesAutoFillHeuristicController: Bool { get }

    // MARK: Window actions

    /// Cancel a native picker with the keyboard in `window`; false if none has it.
    func cancelKeyboardPicker(in window: NSWindow?) -> Bool

    /// Whether a native picker has the keyboard in `window`.
    func hasKeyboardPicker(in window: NSWindow?) -> Bool

    /// An overlay terminal with the keyboard in `window`, which close and
    /// reset act on instead of the window's focused surface.
    func keyboardOverlay(in window: NSWindow?) -> Ghostty.SurfaceView?

    // MARK: Surfaces

    /// For an overlay terminal, the pane it is laid over: split, tab and
    /// window actions from the overlay act on that pane.
    func pane(forOverlay view: Ghostty.SurfaceView) -> Ghostty.SurfaceView?

    /// A `GHOSTTY_ACTION_PCODE_EVENT` payload from `view`.
    func handleEvent(_ payload: String, from view: Ghostty.SurfaceView)

    /// The surface the window treats as focused while `view` has the keyboard.
    func windowSurface(for view: Ghostty.SurfaceView) -> Ghostty.SurfaceView

    /// Hide the resize size pill for `view`.
    func suppressesResizeOverlay(_ view: Ghostty.SurfaceView) -> Bool

    /// Height from the bottom of `view` that takes clicks; nil for all of it.
    func clickableHeight(_ view: Ghostty.SurfaceView) -> CGFloat?

    /// Skip upstream's "first click only focuses" for `view`.
    func clicksThroughOnFocus(_ view: Ghostty.SurfaceView) -> Bool

    /// Drop mouse movement over `view` (no cursor shape or mouse report).
    func ignoresMouse(_ view: Ghostty.SurfaceView) -> Bool

    /// Whether focus-follows-mouse may focus `view`.
    func allowsMouseFocus(_ view: Ghostty.SurfaceView) -> Bool

    func didBecomeFirstResponder(_ view: Ghostty.SurfaceView)
    func didMouseUp(_ view: Ghostty.SurfaceView)
    func willKeyDown(_ view: Ghostty.SurfaceView, _ event: NSEvent)

    /// The session `view` showed, saved with window state.
    func restorableSession(_ view: Ghostty.SurfaceView) -> String?

    /// The initial input that reopens a restored `session`.
    func resumeInput(session: String?) -> String?

    /// A `file:` link clicked in `view` (a matched path or an OSC 8 target);
    /// return true if handled instead of upstream's opener.
    func openLocalFile(_ url: URL, from view: Ghostty.SurfaceView) -> Bool

    /// An `http(s)` link clicked in `view` that upstream would open without
    /// asking; return true if handled instead of upstream's opener.
    func openWebLink(_ url: URL, from view: Ghostty.SurfaceView) -> Bool

    // MARK: SwiftUI

    /// What InspectorView shows for a surface (upstream: `SurfaceWrapper`).
    func surfaceContent(_ view: Ghostty.SurfaceView, isSplit: Bool) -> AnyView

    /// Laid over the surface and its inspector.
    func surfaceOverlay(_ view: Ghostty.SurfaceView) -> AnyView

    // MARK: Debug socket

    /// Run a debug socket command `DebugCommands` doesn't know; false if
    /// this doesn't know it either.
    func debugCommand(
        _ cmd: String,
        _ args: [String: Any],
        _ finish: @escaping DebugCommands.Reply
    ) throws -> Bool

    /// Extra fields for the debug socket's description of `view`.
    func debugInfo(_ view: Ghostty.SurfaceView) -> [String: Any]
}

enum PCodeHooks {
    static let shared: PCodeAppHooks = PCodeAppHooksImpl()
}
