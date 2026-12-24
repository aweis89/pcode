import AppKit
import Combine

/// One window's Browser: what it shows and where (docked, popped out, split), its ⌘T palette,
/// and the extra Browser windows opened from it. Tabs belong to `registry`, which every window
/// shares. The methods sit beside the features they serve, in extensions across the
/// `Browser*` files.
///
/// Views observe this store alone: `observeWindow` relays the window's changes that `host`
/// reads, so anything reachable from here redraws them.
final class WindowBrowser: ObservableObject {
    /// What the Browser reads from its window and asks of it. The Browser never sees the
    /// window's model, so a new need shows up here.
    struct Host {
        // The window
        let window: () -> NSWindow?
        let bringForward: @MainActor () -> Void
        let layout: () -> SpaceLayout
        let showBrowserSpace: @MainActor () -> Void
        let hideBrowserSpace: @MainActor () -> Void
        /// A Space is being put back, and publishes its final Browser state at the end.
        let isRestoringSpace: () -> Bool
        /// The directory picker, Quick Add or the task editor is up.
        let hasSheet: () -> Bool
        let closeDirectoryPicker: @MainActor () -> Void
        /// The docked Conductor is focused, or covers the space.
        let conductorHasKeyboard: @MainActor () -> Bool
        let canNavigate: @MainActor (NavigationHistory.Direction) -> Bool
        let navigate: @MainActor (NavigationHistory.Direction) -> Void

        // Spaces and the app's other windows. Moving to a Space can land in another window.
        let spaceID: @MainActor () -> UUID?
        let space: @MainActor () -> Space?
        let switchSpace: @MainActor (UUID) -> WindowBrowser?
        let revealProject: @MainActor (String) -> WindowBrowser?
        let windows: @MainActor () -> [WindowBrowser]

        // Sessions
        let panes: () -> [SessionPane]
        let selectedPane: () -> SessionPane?
        /// Every pane this window has on screen or would show: split, selected, terminal, Peek.
        let shownPanes: @MainActor () -> [SessionPane]
        let sessionTitle: @MainActor (SessionPane) -> String
        let projectName: @MainActor (SessionPane) -> String
        let projectPath: (SessionPane) -> String
        let projectPaths: () -> [String]
        let selectSession: @MainActor (SessionPane) -> Void
        /// Type in the selected session, or the launcher when there is none.
        let focusSession: @MainActor () -> Void
        let newSession: @MainActor (_ directory: String) -> SessionPane?
        /// Show the shared Browser surface beside Sessions (or focus it if already visible).
        /// When `requireSplit` is true, restore Sessions beside Browser even from full-width Browser.
        let showBrowserBesideSessions: @MainActor (_ focusBrowser: Bool, _ requireSplit: Bool) -> Void
    }

    let registry: BrowserRegistry
    /// Docked or popped out, focus, split.
    let presentation = GlobalBrowserPresentation()
    /// The Browser's ⌘T palette (⌃⌘G starts it in tab mode), and which window shows it.
    @Published var palette: BrowserPaletteRequest?
    /// File > New Browser Window windows, each with its own tabs (`BrowserWindows.swift`).
    @MainActor var windowControllers: [BrowserWindowController] = []
    var terminateObserver: NSObjectProtocol?

    let host: Host
    let peek: PeekController
    let sessionSearch: SessionSearchModel
    let ghostty: Ghostty.App
    /// Which window Quick Keys letters: the rows and badges here belong to it.
    let quickKeysWindow: ObjectIdentifier
    /// The app's first window, which owns the one assistant. Nil in that window itself.
    private let shared: WindowBrowser?
    private var windowSubscription: AnyCancellable?
    private var presentationSubscription: AnyCancellable?
    private var pictureInPictureSubscription: AnyCancellable?

    init(
        registry: BrowserRegistry, host: Host, peek: PeekController, sessionSearch: SessionSearchModel,
        ghostty: Ghostty.App, quickKeysWindow: ObjectIdentifier, sharing shared: WindowBrowser?
    ) {
        self.registry = registry
        self.host = host
        self.peek = peek
        self.sessionSearch = sessionSearch
        self.ghostty = ghostty
        self.quickKeysWindow = quickKeysWindow
        self.shared = shared
        presentation.visibilityInputsChanged = { [weak self] in self?.notifyVisibilityChanged() }
        presentationSubscription = presentation.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    /// Changes to the state this store owns. The window forwards these; forwarding
    /// `objectWillChange` would send it its own changes back.
    var stateWillChange: AnyPublisher<Void, Never> {
        presentation.objectWillChange.merge(with: $palette.dropFirst().map { _ in }).eraseToAnyPublisher()
    }

    /// Relay every change to what `host` and the stores here read. A value a view reads through
    /// this store without its publisher in `changes` compiles, and goes stale on screen.
    func observeWindow(_ changes: [AnyPublisher<Void, Never>]) {
        windowSubscription = Publishers.MergeMany(changes).sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    /// Once per app: the PiP window's return button names a tab, not a window.
    func observePictureInPicture() {
        pictureInPictureSubscription = NotificationCenter.default
            .publisher(for: BrowserTab.pictureInPictureReturnRequest)
            .sink { [weak self] note in
                guard let tab = note.object as? BrowserTab else { return }
                MainActor.assumeIsolated { self?.returnFromPictureInPicture(tab) }
            }
    }

    // MARK: Assistant

    /// The projectless browser assistant (`BrowserAssistantPanel`); its process starts on first use.
    @MainActor private lazy var ownAssistant = BrowserAssistant(source: .init(
        stores: { [weak self] in self?.assistantStores ?? [] },
        currentTabID: { [weak self] in self?.host.windows().first?.displayedStore.activeTab.id }
    ))
    @MainActor var assistant: BrowserAssistant { (shared ?? self).ownAssistant }

    // MARK: The window's current values

    var window: NSWindow? { host.window() }
    var layout: SpaceLayout { host.layout() }
    /// The Browser is the window's focused space.
    var isFocused: Bool { layout.focused == .browser }
    var panes: [SessionPane] { host.panes() }
    var selectedPane: SessionPane? { host.selectedPane() }
    var currentProjectPath: String? { selectedPane.map(host.projectPath) }
    @MainActor var activeSpaceID: UUID { host.spaceID() ?? registry.activeSpaceID }
    @MainActor var activeSpace: Space { host.space() ?? registry.activeSpace }
}
