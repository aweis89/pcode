import AppKit
import Combine

/// How one workspace window presents Conductor: shown or hidden, docked or popped out,
/// how wide, and which projects it is scoped to. The conversation itself is app-wide
/// (`PCodeWorkspace.Resources.conductorPane`); this is only the window's view of it.
///
/// The workspace forwards these changes as its own, so views observing the workspace
/// still update; a view that only needs Conductor's presentation can observe this instead.
final class PCodeConductorPresentation: ObservableObject {
    /// Shows the docked Conductor side card in `detailPane` (unless popped out).
    @Published var isShowing = false
    /// Conductor is hosted in its own detached macOS window.
    @Published var isPoppedOut = false
    /// Width fraction of the docked side card (persisted across drags and launches).
    @Published var widthFraction: CGFloat = PCodeConductorLayout.loadFraction()
    /// Active scope for Conductor queries (`All projects` vs `Current project`).
    @Published var scope: PCodeConductorScope = PCodeConductor.loadScope()
    /// Project explicitly chosen in Conductor's project dropdown (scoped to `conductorProfileID`).
    @Published var selectedProjectPath: String?
    /// Project whose activity disclosure is open in the docked or popped-out Conductor.
    @Published var expandedCoordinationPath: String?
    /// Passthrough view tracking the docked card's bounds for Full Keyboard Access focus checks.
    weak var cardBoundsView: NSView?
    /// The detached window while popped out.
    var windowController: PCodeConductorWindowController?
    /// Where focus returns when Conductor is dismissed.
    weak var previousResponder: NSResponder?

    /// Docked and on screen.
    var isDockedVisible: Bool { isShowing && !isPoppedOut }
}
