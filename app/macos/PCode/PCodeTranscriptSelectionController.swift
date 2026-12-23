import AppKit

/// The transcript's selected text: what is selected, the press or drag changing it, and the
/// pasteboard it is copied to.
///
/// Rows are passed in as they are needed, by index: `textLength` is the UTF-16 length of a
/// row's text as shown. The transcript finds the position under the pointer and draws the
/// selection in the rows on screen.
@MainActor
final class PCodeTranscriptSelectionController {
    /// What the transcript does when the selection changes.
    struct ViewActions {
        /// Draw the selection in the mounted rows. Also called when it is cleared again.
        let showSelection: () -> Void
        /// The selected text is different: tell accessibility clients.
        let selectedTextChanged: () -> Void
    }

    private let view: ViewActions

    private(set) var selection: PCodeTranscriptSelection? {
        didSet {
            // A plain click sets a collapsed selection on mouseDown and clears it
            // on mouseUp; neither changes the selected text, so don't notify.
            let effective = selection.flatMap { $0.isEmpty ? nil : $0 }
            let previous = oldValue.flatMap { $0.isEmpty ? nil : $0 }
            if effective != previous { view.selectedTextChanged() }
        }
    }

    /// The mouse button is down on the transcript's text.
    private(set) var isDragging = false
    /// The pointer moved since the button went down.
    private var pressMoved = false
    /// This press opened a link's preview, so letting go neither clicks nor selects.
    private(set) var pressOpenedPreview = false

    /// Where Copy puts text; tests swap in a private pasteboard.
    var pasteboard: NSPasteboard = .general

    init(view: ViewActions) {
        self.view = view
    }

    var hasSelectedText: Bool { selection.map { !$0.isEmpty } ?? false }

    // MARK: Selecting

    func select(_ newSelection: PCodeTranscriptSelection?) {
        selection = newSelection
        view.showSelection()
    }

    func selectAll(rowCount: Int, textLength: (Int) -> Int) {
        guard let all = PCodeTranscriptSelection.all(rowCount: rowCount, textLength: textLength) else { return }
        select(all)
    }

    /// Forget the selection along with the rows it was in, which are leaving the screen.
    func rowsReplaced() {
        selection = nil
    }

    // MARK: Pressing and dragging

    /// The button went down at `position`, or where there is no row.
    func press(at position: PCodeTranscriptSelection.Position?) {
        pressOpenedPreview = false
        pressMoved = false
        guard let position else {
            select(nil)
            return
        }
        isDragging = true
        select(PCodeTranscriptSelection(anchor: position, focus: position))
    }

    /// The pointer moved with the button down. False when that selects nothing.
    func dragMoved() -> Bool {
        guard isDragging, selection != nil else { return false }
        pressMoved = true
        return true
    }

    func extend(to position: PCodeTranscriptSelection.Position) {
        guard var extended = selection else { return }
        extended.focus = position
        select(extended)
    }

    /// The press turned into a link's preview.
    func previewOpened() {
        pressOpenedPreview = true
        isDragging = false
    }

    /// Whether letting go now is a plain click.
    var pressIsClick: Bool { !pressMoved && !pressOpenedPreview }

    func release() {
        isDragging = false
    }

    // MARK: Rows changing

    /// Where the selection starts and ends by row ID, to find it again with `restore` once
    /// the rows have changed.
    func endpoints(in items: [PCodeTranscriptItem]) -> PCodeTranscriptSelection.Endpoints? {
        selection.flatMap { .init(of: $0, in: items) }
    }

    /// Put the selection back on the text it was on. It is dropped if either end's row is
    /// gone; without `endpoints` it is only kept inside the rows there are.
    func restore(
        _ endpoints: PCodeTranscriptSelection.Endpoints?,
        rowCount: Int,
        rowIndex: (String) -> Int?,
        textLength: (Int) -> Int
    ) {
        guard let endpoints else {
            clamp(rowCount: rowCount, textLength: textLength)
            return
        }
        select(worthKeeping(endpoints.selection(rowIndex: rowIndex, textLength: textLength)))
    }

    /// Keep the selection inside the rows there are. The caller mounts the rows next, which
    /// draws it.
    func clamp(rowCount: Int, textLength: (Int) -> Int) {
        guard let current = selection else { return }
        selection = worthKeeping(current.clamped(rowCount: rowCount, textLength: textLength))
    }

    /// An empty selection is where a press started, which its drag still needs; otherwise it
    /// is nothing.
    private func worthKeeping(_ selection: PCodeTranscriptSelection?) -> PCodeTranscriptSelection? {
        isDragging || selection?.isEmpty == false ? selection : nil
    }

    // MARK: Copying

    func copy(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
