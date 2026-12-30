import AppKit
import Combine

/// The global Take Screenshot shortcut: pick a region or window over any app, and Pcode comes
/// forward with the picture in the open session's draft. Esc leaves you where you were.
@MainActor
final class ScreenshotShortcut {
    static let shared = ScreenshotShortcut()

    /// One capture at a time: a second press would put another crosshair over the first.
    private var capturing = false
    /// Shots taken with no session open, for the next one that opens.
    private var waiting: [PastedImage.Pasted] = []
    private var nextSession: AnyCancellable?

    /// Overridable for tests.
    var isReady: () -> Bool = { ComposerSession.screenRecordingReady() }
    var capture: (@escaping @Sendable (PastedImage.Pasted?) -> Void) -> Void = {
        PastedImage.takeScreenshot(completion: $0)
    }
    var workspace: () -> Workspace? = { AgentStatusStore.frontWorkspace() }

    func press() {
        guard !capturing else { return }
        // Set first: the permission alert runs its own event loop, which can deliver a second press.
        capturing = true
        guard isReady() else {
            capturing = false
            return
        }
        capture { [weak self] shot in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finish(shot) }
            }
        }
    }

    private func finish(_ shot: PastedImage.Pasted?) {
        capturing = false
        guard let shot else { return }
        guard let workspace = workspace() else { return NSSound.beep() }
        waiting.append(shot)
        guard !deliver(to: workspace) else { return }
        workspace.openDirectoryPicker()
        // It may be opened in another window. Not the sessions already open in those.
        nextSession = Publishers.MergeMany(workspace.presentations.map { window in
            window.$selected.dropFirst().compactMap { [weak window] in $0 == nil ? nil : window }
        })
            // `$selected` publishes before it is stored.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] window in
                MainActor.assumeIsolated { _ = self?.deliver(to: window) }
            }
    }

    /// Put every waiting shot in the open session's draft. False when no session is open.
    private func deliver(to workspace: Workspace) -> Bool {
        guard let composer = workspace.revealComposerForScreenshot() else { return false }
        nextSession = nil
        composer.insertScreenshots(waiting)
        waiting = []
        return true
    }
}

extension Workspace {
    /// Show the composer a screenshot goes to: Conductor's when it is docked here and has the
    /// keyboard or covers the session, else the open session's. Nil when no session is open.
    @MainActor
    func revealComposerForScreenshot() -> ComposerSession? {
        if isConductorSplitOverlay || isConductorFocused, let composer = conductorPane?.composer {
            return composer
        }
        guard let pane = selectedPane else { return nil }
        showingDirectoryPicker = false
        select(pane)
        uncover(pane)
        pane.revealComposer()
        return pane.composer
    }
}

extension ComposerSession {
    /// Add shots taken from another app. Text left selected in the draft stays: the user can't see
    /// it there, so they didn't mean to replace it.
    func insertScreenshots(_ shots: [PastedImage.Pasted]) {
        let textView = editor.textView
        textView.setSelectedRange(NSRange(location: NSMaxRange(textView.selectedRange()), length: 0))
        insertPasted(shots)
    }
}
