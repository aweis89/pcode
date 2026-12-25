import AppKit

/// The transcript's selected text: what is selected, the press or drag changing it, and the
/// pasteboard it is copied to.
///
/// Rows are passed in as they are needed, by index: `textLength` is the UTF-16 length of a
/// row's text as shown. The transcript finds the position under the pointer and draws the
/// selection in the rows on screen.
@MainActor
final class TranscriptSelectionController {
    /// What the transcript does when the selection changes.
    struct ViewActions {
        /// Draw the selection in the mounted rows. Also called when it is cleared again.
        let showSelection: () -> Void
        /// The selected text is different: tell accessibility clients.
        let selectedTextChanged: () -> Void
    }

    /// How much text a click takes, by how many times it was clicked.
    enum Unit {
        case character, word, line

        init(clickCount: Int) {
            self = clickCount >= 3 ? .line : clickCount == 2 ? .word : .character
        }

        /// The word or line at `position` in its row's `text`; empty for a character.
        func selection(at position: TranscriptSelection.Position, in text: String) -> TranscriptSelection {
            let range = range(at: position.utf16Offset, in: text)
            func end(_ offset: Int) -> TranscriptSelection.Position {
                .init(itemIndex: position.itemIndex, utf16Offset: offset)
            }
            return TranscriptSelection(anchor: end(range.location), focus: end(NSMaxRange(range)))
        }

        private func range(at offset: Int, in text: String) -> NSRange {
            let string = text as NSString
            guard self != .character, string.length > 0 else { return NSRange(location: offset, length: 0) }
            let index = min(max(0, offset), string.length - 1)
            guard self == .line else {
                // Past a line's end, the word before it.
                let blank = CharacterSet.whitespacesAndNewlines
                func isBlank(_ at: Int) -> Bool {
                    UnicodeScalar(string.character(at: at)).map(blank.contains) ?? false
                }
                let word = index > 0 && string.character(at: index).isLineBreak && !isBlank(index - 1)
                    ? index - 1 : index
                return NSAttributedString(string: text).doubleClick(at: word)
            }
            var start = 0, contentsEnd = 0
            string.getLineStart(
                &start, end: nil, contentsEnd: &contentsEnd, for: NSRange(location: index, length: 0))
            return NSRange(location: start, length: contentsEnd - start)
        }
    }

    private let view: ViewActions

    private(set) var selection: TranscriptSelection? {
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
    /// What the press selects and its drag grows by.
    private(set) var unit = Unit.character
    /// The word or line a double or triple click chose, which its drag keeps selected.
    private var pressed: TranscriptSelection?
    /// `pressed` by row ID, while the rows change.
    private var pressedEndpoints: TranscriptSelection.Endpoints?
    /// This press opened a link's preview, so letting go neither clicks nor selects.
    private(set) var pressOpenedPreview = false

    /// Where Copy puts text; tests swap in a private pasteboard.
    var pasteboard: NSPasteboard = .general

    init(view: ViewActions) {
        self.view = view
    }

    var hasSelectedText: Bool { selection.map { !$0.isEmpty } ?? false }

    // MARK: Selecting

    func select(_ newSelection: TranscriptSelection?) {
        selection = newSelection
        view.showSelection()
    }

    func selectAll(rowCount: Int, textLength: (Int) -> Int) {
        guard let all = TranscriptSelection.all(rowCount: rowCount, textLength: textLength) else { return }
        select(all)
    }

    /// Forget the selection along with the rows it was in, which are leaving the screen.
    func rowsReplaced() {
        selection = nil
    }

    // MARK: Pressing and dragging

    /// The button went down at `position`, or where there is no row. `extending` (Shift) moves
    /// the end of the selection there is. `text` is a row's text as shown.
    func press(
        at position: TranscriptSelection.Position?, unit: Unit = .character, extending: Bool = false,
        text: (Int) -> String = { _ in "" }
    ) {
        pressOpenedPreview = false
        pressMoved = false
        self.unit = .character
        guard let position else {
            select(nil)
            return
        }
        isDragging = true
        if extending, hasSelectedText {
            pressMoved = true
            extend(to: position)
            return
        }
        let chosen = unit.selection(at: position, in: text(position.itemIndex))
        if !chosen.isEmpty {
            pressMoved = true
            self.unit = unit
            pressed = chosen
        }
        select(chosen)
    }

    /// The pointer moved with the button down. False when that selects nothing.
    func dragMoved() -> Bool {
        guard isDragging, selection != nil else { return false }
        pressMoved = true
        return true
    }

    func extend(to position: TranscriptSelection.Position, text: (Int) -> String = { _ in "" }) {
        guard var extended = selection else { return }
        if unit != .character, let pressed {
            let reached = unit.selection(at: position, in: text(position.itemIndex))
            extended = reached.lower < pressed.lower
                ? TranscriptSelection(anchor: pressed.upper, focus: reached.lower)
                : TranscriptSelection(anchor: pressed.lower, focus: max(pressed.upper, reached.upper))
        } else {
            extended.focus = position
        }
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
    func endpoints(in items: [TranscriptItem]) -> TranscriptSelection.Endpoints? {
        pressedEndpoints = unit == .character ? nil : pressed.flatMap { .init(of: $0, in: items) }
        return selection.flatMap { .init(of: $0, in: items) }
    }

    /// Put the selection back on the text it was on. It is dropped if either end's row is
    /// gone; without `endpoints` it is only kept inside the rows there are.
    func restore(
        _ endpoints: TranscriptSelection.Endpoints?,
        rowCount: Int,
        rowIndex: (String) -> Int?,
        textLength: (Int) -> Int
    ) {
        guard let endpoints else {
            clamp(rowCount: rowCount, textLength: textLength)
            return
        }
        // A drag by word or line goes on from the same one, or by character once that is gone.
        pressed = pressedEndpoints?.selection(rowIndex: rowIndex, textLength: textLength)
        if pressed == nil { unit = .character }
        select(worthKeeping(endpoints.selection(rowIndex: rowIndex, textLength: textLength)))
    }

    /// Keep the selection inside the rows there are. The caller mounts the rows next, which
    /// draws it.
    func clamp(rowCount: Int, textLength: (Int) -> Int) {
        unit = .character
        guard let current = selection else { return }
        selection = worthKeeping(current.clamped(rowCount: rowCount, textLength: textLength))
    }

    /// An empty selection is where a press started, which its drag still needs; otherwise it
    /// is nothing.
    private func worthKeeping(_ selection: TranscriptSelection?) -> TranscriptSelection? {
        isDragging || selection?.isEmpty == false ? selection : nil
    }

    // MARK: Copying

    func copy(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

private extension unichar {
    var isLineBreak: Bool { self == 0x0A || self == 0x0D || self == 0x2028 || self == 0x2029 }
}
