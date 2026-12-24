import AppKit
import Combine

/// How one workspace window presents the global Browser: docked or popped out, which
/// store has focus, and what its split view mounts. The tabs themselves are app-wide
/// (`BrowserRegistry`); this is only the window's view of them.
///
/// `WindowBrowser` owns it and forwards these changes as its own. Changes to anything
/// that decides whether the global store is on screen call `visibilityInputsChanged`, which
/// tells the registry.
final class GlobalBrowserPresentation: ObservableObject {
    /// When true, `WindowBrowser.globalStore` is hosted in its own detached macOS window.
    @Published var isPoppedOut = false {
        didSet { if oldValue != isPoppedOut { visibilityInputsChanged() } }
    }
    /// Active tabs and stores mounted in the split view (empty when unsplit).
    @Published var splitState = GlobalBrowserSplitState() {
        didSet { if oldValue != splitState { visibilityInputsChanged() } }
    }
    /// The store the Browser shows, when it isn't the global one.
    @Published var focusStore: InspectorBrowserStore? {
        didSet { if oldValue !== focusStore { visibilityInputsChanged() } }
    }
    /// Shared by the title bar, browser sidebar and page overlay. Publish only threshold crossings.
    @Published var toolbarFitsAddress = true
    /// Rotate the owner on unmount, even when SwiftUI coalesces Browser → Browser switches.
    @MainActor lazy var split = BrowserSplit()
    /// The detached window while popped out.
    var windowController: GlobalBrowserWindowController?
    /// Set by `WindowBrowser`.
    var visibilityInputsChanged: () -> Void = {}

    var splitTabIDs: Set<UUID> { splitState.tabIDs }
    var splitStoreIDs: Set<UUID> { splitState.storeIDs }
}
