import AppKit

/// The transcript's side of its find bar: the finder to keep told of changes, and the index
/// that lays every row's text end to end. Building the index reads the whole transcript, so
/// it waits until something asks and lasts until the rows change.
@MainActor
final class PCodeTranscriptFind {
    private weak var finder: NSTextFinder?
    private var cachedIndex: PCodeTranscriptSearchIndex?

    func attach(_ finder: NSTextFinder) {
        self.finder = finder
    }

    /// Call before the rows change, so the finder never reads rows it has stale ranges for.
    func contentWillChange() {
        finder?.noteClientStringWillChange()
    }

    /// Call once the rows have changed.
    func contentDidChange() {
        cachedIndex = nil
    }

    /// The index of the rows as they are now. `textLength` is a row's UTF-16 length, asked
    /// for only when the index has to be built.
    func index(rowCount: Int, textLength: (Int) -> Int) -> PCodeTranscriptSearchIndex {
        if let cachedIndex { return cachedIndex }
        let built = PCodeTranscriptSearchIndex(itemUTF16Lengths: (0..<rowCount).map(textLength))
        cachedIndex = built
        return built
    }

    /// Whether the find menu item carrying `tag` applies.
    func validates(tag: Int) -> Bool {
        guard let finder, let action = NSTextFinder.Action(rawValue: tag) else { return false }
        return finder.validateAction(action)
    }

    /// Carry out the find action a menu item or control stands for; anything else opens the bar.
    func perform(from sender: Any?) {
        guard let finder else { return }
        let tag = (sender as? NSMenuItem)?.tag ?? (sender as? NSControl)?.tag
            ?? NSTextFinder.Action.showFindInterface.rawValue
        guard let action = NSTextFinder.Action(rawValue: tag), finder.validateAction(action) else { return }
        finder.performAction(action)
    }
}
