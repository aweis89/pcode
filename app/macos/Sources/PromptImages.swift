import AppKit
import SwiftUI

/// The pictures a prompt names by path, as `pcode.prompt_images` finds them. The path stays in
/// the text, so drafts, history, forks and the host see what they always did; the editor and
/// the sent prompt draw it as "Image 1" and show the picture.
enum PromptImages {
    struct Reference: Equatable, Identifiable {
        /// The path as written, with its quotes.
        let range: NSRange
        let file: URL
        /// Counted from one; a picture named twice keeps its number.
        let number: Int

        var id: Int { range.location }
        var label: String { "Image \(number)" }
    }

    /// `pcode.images.IMAGE_SUFFIXES`.
    private static let suffixes: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]
    /// `pcode.prompt_images._TOKEN`, `_FENCE` and `_QUOTE`.
    private static let token = try! NSRegularExpression(
        pattern: #"(?<!\S)"([^"\n]+)"(?=[\s.,;:!?)\]]|$)|(?<!\S)'([^'\n]+)'(?=[\s.,;:!?)\]]|$)|((?:\\.|\S)+)"#)
    private static let unread = try! NSRegularExpression(
        pattern: #"^(```|~~~)[\s\S]*?^\1|^ {0,3}>.*$"#, options: .anchorsMatchLines)
    private static let wrapping = CharacterSet(charactersIn: "`<([{*_\"'")
    private static let trailing = CharacterSet(charactersIn: "`>)]}.,;:!?*_\"'")
    /// Longer than anyone types: a pasted log is not worth searching on every key.
    private static let maxLength = 100_000

    /// Pictures named by a whole path (`/…`, `~/…`), as a paste or a drop writes them. A path in
    /// the workspace was typed to be read, so it stays as it is.
    /// Quoted lines and fenced blocks don't count, as the host doesn't attach those.
    static func references(in text: String) -> [Reference] {
        let whole = text as NSString
        guard whole.length <= maxLength, text.contains("/"),
              suffixes.contains(where: { text.range(of: "." + $0, options: .caseInsensitive) != nil }) else { return [] }
        let all = NSRange(location: 0, length: whole.length)
        let skipped = unread.matches(in: text, range: all).map(\.range)
        var numbers: [String: Int] = [:]
        var references: [Reference] = []
        for match in token.matches(in: text, range: all) {
            guard !skipped.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { continue }
            var range = match.range
            let written: String
            if let quoted = [1, 2].map(match.range(at:)).first(where: { $0.location != NSNotFound }) {
                written = whole.substring(with: quoted)
            } else {
                range = trimmed(match.range, in: whole)
                written = whole.substring(with: range)
                    .replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression)
            }
            guard range.length > 0, let file = file(written), exists(file) else { continue }
            let number = numbers[file.path] ?? numbers.count + 1
            numbers[file.path] = number
            references.append(Reference(range: range, file: file, number: number))
        }
        return references
    }

    private static func trimmed(_ range: NSRange, in text: NSString) -> NSRange {
        func holds(_ set: CharacterSet, _ at: Int) -> Bool {
            UnicodeScalar(text.character(at: at)).map(set.contains) ?? false
        }
        var start = range.location, end = NSMaxRange(range)
        while start < end, holds(wrapping, start) { start += 1 }
        while end > start, holds(trailing, end - 1) { end -= 1 }
        return NSRange(location: start, length: end - start)
    }

    private static func file(_ written: String) -> URL? {
        let path = written.hasPrefix("~/") ? NSHomeDirectory() + written.dropFirst() : written
        guard path.hasPrefix("/"), !path.contains("\0"),
              suffixes.contains((path as NSString).pathExtension.lowercased()) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: false)
    }

    /// Files already found, so a row keeps its height when one is cleaned up later. Text is laid
    /// out on the main thread only, as is everything that asks.
    private static var found: Set<String> = []

    /// Whether to show `file`. A paste counts even once it is deleted (after `pasteDays`): the
    /// message had a picture, and the long path in its place would say less.
    private static func exists(_ file: URL) -> Bool {
        let path = file.path
        if found.contains(path) || path.hasPrefix(PastedImage.pastesDirectory.path + "/") { return true }
        // Never wait on a disk that may be asleep or gone.
        guard !path.hasPrefix("/Volumes/"), !path.hasPrefix("/Network/"),
              FileManager.default.fileExists(atPath: path) else { return false }
        found.insert(path)
        return true
    }

    /// `text` with each picture's path as its label, where only words can be shown.
    static func displayText(_ text: String) -> String {
        let found = references(in: text)
        guard !found.isEmpty else { return text }
        let out = NSMutableString(string: text)
        for reference in found.reversed() { out.replaceCharacters(in: reference.range, with: reference.label) }
        return out as String
    }

    /// The same for a sent prompt as it is drawn. `prompt` is its source: the quotes in it no
    /// longer look like quotes in `text`.
    static func label(_ text: NSMutableAttributedString, of prompt: String, color: NSColor) {
        let numbers = Dictionary(references(in: prompt).map { ($0.file, $0.label) }) { first, _ in first }
        guard !numbers.isEmpty else { return }
        for reference in references(in: text.string).reversed() {
            guard let label = numbers[reference.file] else { continue }
            var attributes = text.attributes(at: reference.range.location, effectiveRange: nil)
            attributes[.link] = nil
            attributes[.underlineStyle] = nil
            attributes[.foregroundColor] = color
            text.replaceCharacters(
                in: reference.range, with: NSAttributedString(string: label, attributes: attributes))
        }
    }

    /// The pictures `text` names, in order, each once.
    static func files(in text: String) -> [URL] {
        var seen: Set<URL> = []
        return references(in: text).map(\.file).filter { seen.insert($0).inserted }
    }

    // MARK: Pill in the editor

    /// The label standing in for a path in the editor.
    static func pill(_ label: String, font: NSFont, accent: NSColor) -> NSTextAttachment {
        let words = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: max(10, font.pointSize - 1.5), weight: .medium), .foregroundColor: accent,
        ])
        let symbol = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: max(9, font.pointSize - 3.5), weight: .medium)
                .applying(.init(paletteColors: [accent])))
        let text = words.size(), icon = symbol?.size ?? .zero
        let height = ceil(font.ascender - font.descender)
        let size = CGSize(width: ceil(6 + icon.width + 4 + text.width + 7), height: height)
        let attachment = NSTextAttachment()
        attachment.image = NSImage(size: size, flipped: false) { rect in
            accent.withAlphaComponent(0.14).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5).fill()
            symbol?.draw(in: CGRect(x: 6, y: (rect.height - icon.height) / 2, width: icon.width, height: icon.height))
            words.draw(at: CGPoint(x: 6 + icon.width + 4, y: (rect.height - text.height) / 2))
            return true
        }
        attachment.bounds = CGRect(x: 0, y: floor(font.descender), width: size.width, height: height)
        return attachment
    }
}

// MARK: - Thumbnail

/// A small picture of a file: click for the large view, drag it out, right-click for the rest.
final class ThumbnailView: NSView, NSDraggingSource, TranscriptControl {
    private static let reader = DispatchQueue(label: "pcode.thumbnails", qos: .userInitiated)
    private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 60
        return cache
    }()

    let file: URL
    /// What the large view steps through; this file alone when empty.
    var files: [URL] = []
    var ask: ((ComposerQuote) -> Void)?
    private(set) var isMissing = false
    private var picture: NSImage?
    private let missing = NSImageView()
    private var dragStart: NSPoint?
    private var hasLoaded = false

    init(file: URL, label: String? = nil, radius: CGFloat = 8) {
        self.file = file
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        missing.image = NSImage(systemSymbolName: "photo.badge.exclamationmark", accessibilityDescription: nil)
        missing.contentTintColor = .tertiaryLabelColor
        missing.isHidden = true
        addSubview(missing)
        toolTip = file.lastPathComponent
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Enlarge \(label ?? file.lastPathComponent)")
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// A file rewritten under the same name is a different picture.
    private static func key(_ file: URL) -> NSString {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let changed = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(file.path) \(changed)" as NSString
    }

    /// Read only once it is on screen: rows are also laid out offscreen to measure them.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !hasLoaded else { return }
        hasLoaded = true
        load()
    }

    private func load() {
        Self.reader.async { [weak self, file] in
            let key = Self.key(file)
            let picture = Self.cache.object(forKey: key) ?? MarkdownImage.thumbnail(file, maxPixels: 640)
            if let picture { Self.cache.setObject(picture, forKey: key) }
            DispatchQueue.main.async { self?.show(picture) }
        }
    }

    private func show(_ picture: CGImage?) {
        isMissing = picture == nil
        missing.isHidden = picture != nil
        self.picture = picture.map { NSImage(cgImage: $0, size: .zero) }
        needsDisplay = true
        if picture == nil { toolTip = "\(file.lastPathComponent) is no longer there" }
        applyColors()
    }

    /// Fills the view, cropping what doesn't fit; the top matters more than the bottom. Drawn,
    /// not set as the layer's contents, which come out upside down inside SwiftUI.
    override func draw(_ dirtyRect: NSRect) {
        guard let picture, picture.size.width > 0, picture.size.height > 0 else { return }
        let scale = max(bounds.width / picture.size.width, bounds.height / picture.size.height)
        let size = CGSize(width: picture.size.width * scale, height: picture.size.height * scale)
        NSGraphicsContext.current?.imageInterpolation = .high
        picture.draw(
            in: CGRect(
                x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 4, width: size.width,
                height: size.height),
            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
            layer?.backgroundColor = NSColor.quaternarySystemFill.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func layout() {
        super.layout()
        missing.frame = CGRect(x: bounds.midX - 12, y: bounds.midY - 12, width: 24, height: 24)
    }

    // MARK: Opening, dragging, menu

    @discardableResult func open() -> Bool {
        guard !isMissing else { return false }
        let shown = files.filter { WorkspacePreview.localFile($0) != nil }
        let index = shown.firstIndex(of: file)
        return WorkspacePreview.showMedia(index == nil ? [file] : shown, at: index ?? 0, ask: ask, from: self)
    }

    override func accessibilityPerformPress() -> Bool { open() }
    override func resetCursorRects() { if !isMissing { addCursorRect(bounds, cursor: .pointingHand) } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func mouseDown(with event: NSEvent) { dragStart = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, !isMissing,
              hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 else { return }
        dragStart = nil
        let item = NSDraggingItem(pasteboardWriter: file as NSURL)
        let size = MarkdownImage.enlarged(picture?.size ?? bounds.size, in: CGSize(width: 160, height: 160))
        let point = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(
            CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height),
            contents: picture)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        guard dragStart != nil else { return }
        dragStart = nil
        if bounds.contains(convert(event.locationInWindow, from: nil)) { open() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isMissing else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        MediaActions.addItems(for: file, at: nil, to: menu, from: self)
        return menu
    }

    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation { .copy }
}

/// The pictures under a sent prompt's text. Their size never depends on the files, so a row has
/// its height before any is read and keeps it when one is cleaned up.
final class ThumbnailGrid: NSView {
    static let gap: CGFloat = 8
    static let single = CGSize(width: 260, height: 160)
    static let several = CGSize(width: 128, height: 96)

    private(set) var thumbnails: [ThumbnailView] = []

    override var isFlipped: Bool { true }

    static func size(count: Int, width: CGFloat) -> CGSize {
        guard count > 0 else { return .zero }
        let tile = tile(count: count, width: width)
        let columns = columns(count: count, tile: tile, width: width)
        let rows = (count + columns - 1) / columns
        return CGSize(
            width: CGFloat(columns) * (tile.width + gap) - gap, height: CGFloat(rows) * (tile.height + gap) - gap)
    }

    private static func tile(count: Int, width: CGFloat) -> CGSize {
        let tile = count == 1 ? single : several
        return CGSize(width: min(tile.width, max(1, width)), height: tile.height)
    }

    private static func columns(count: Int, tile: CGSize, width: CGFloat) -> Int {
        max(1, min(count, Int((width + gap) / (tile.width + gap))))
    }

    func show(_ files: [URL], width: CGFloat, ask: ((ComposerQuote) -> Void)?) {
        if thumbnails.map(\.file) != files {
            thumbnails.forEach { $0.removeFromSuperview() }
            thumbnails = files.enumerated().map { ThumbnailView(file: $1, label: "Image \($0 + 1)") }
            thumbnails.forEach(addSubview)
        }
        let tile = Self.tile(count: files.count, width: width)
        let columns = Self.columns(count: files.count, tile: tile, width: width)
        for (index, view) in thumbnails.enumerated() {
            view.files = files
            view.ask = ask
            view.frame = CGRect(
                x: CGFloat(index % columns) * (tile.width + Self.gap),
                y: CGFloat(index / columns) * (tile.height + Self.gap), width: tile.width, height: tile.height)
        }
    }
}

/// The pictures a tool call showed the agent, beside its line and no taller than it.
final class RowPictures: NSView {
    private static let size = CGSize(width: 27, height: 18)
    private static let lead: CGFloat = 5
    private static let gap: CGFloat = 4
    private static let most = 3

    private(set) var thumbnails: [ThumbnailView] = []

    override var isFlipped: Bool { true }

    static func width(count: Int) -> CGFloat {
        count == 0 ? 0 : lead + CGFloat(count) * (size.width + gap)
    }

    /// The last few different pictures in `entries`, oldest first.
    static func newest(in entries: [ToolGroupEntry]) -> [String] {
        var paths: [String] = []
        for entry in entries.reversed() {
            guard case .tool(let call) = entry.content, !call.picture.isEmpty, !paths.contains(call.picture)
            else { continue }
            paths.append(call.picture)
            if paths.count == most { break }
        }
        return paths.reversed()
    }

    func show(_ paths: [String], beside line: CGRect) {
        isHidden = paths.isEmpty
        if thumbnails.map(\.file.path) != paths {
            thumbnails.forEach { $0.removeFromSuperview() }
            thumbnails = paths.map {
                ThumbnailView(file: URL(fileURLWithPath: $0), label: "what the agent saw", radius: 3)
            }
            thumbnails.forEach(addSubview)
        }
        frame = CGRect(
            x: line.maxX, y: line.midY - Self.size.height / 2, width: Self.width(count: paths.count),
            height: Self.size.height)
        for (index, view) in thumbnails.enumerated() {
            view.files = thumbnails.map(\.file)
            view.toolTip = "What the agent saw"
            view.frame = CGRect(
                origin: CGPoint(x: Self.lead + CGFloat(index) * (Self.size.width + Self.gap), y: 0), size: Self.size)
        }
    }
}

// MARK: - Above the editor

private struct Thumbnail: NSViewRepresentable {
    let file: URL
    let files: [URL]
    let label: String
    let ask: (ComposerQuote) -> Void

    func makeNSView(context: Context) -> ThumbnailView { ThumbnailView(file: file, label: label) }
    func updateNSView(_ view: ThumbnailView, context: Context) {
        view.files = files
        view.ask = ask
    }
}

/// The pictures the draft names, above the editor.
struct ComposerImageStrip: View {
    @ObservedObject var session: ComposerSession
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    private static let side: CGFloat = 60

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(shown, id: \.file) { tile($0) }
            }
            // Room for the × that overlaps a corner.
            .padding(.top, 6)
            .padding(.trailing, 6)
        }
        .frame(height: Self.side + 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var shown: [PromptImages.Reference] {
        var seen: Set<Int> = []
        return session.draftImages.filter { seen.insert($0.number).inserted }
    }

    private func tile(_ reference: PromptImages.Reference) -> some View {
        Thumbnail(
            file: reference.file, files: shown.map(\.file), label: reference.label,
            ask: { session.addQuote($0) })
            .frame(width: Self.side * 1.35, height: Self.side)
            .overlay(alignment: .bottomLeading) {
                Text("\(reference.number)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(.black.opacity(0.55)))
                    .padding(4)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                Button { session.removeDraftImage(reference.file) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(surfaceColors.background)
                        .frame(width: 16, height: 16)
                        .background(Circle().fill(surfaceColors.foreground.opacity(0.75)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .offset(x: 5, y: -5)
                .help("Remove \(reference.label)")
                .accessibilityLabel("Remove \(reference.label)")
            }
    }
}
