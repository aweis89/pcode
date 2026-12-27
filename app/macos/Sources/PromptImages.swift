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
    private static let maxLength = 20_000

    /// Pictures named by a whole path (`/…`, `~/…`), as a paste or a drop writes them. A path in
    /// the workspace was typed to be read, so it stays as it is.
    /// Quoted lines and fenced blocks don't count, as the host doesn't attach those.
    /// In a `sent` prompt, only the pictures it was sent with.
    static func references(in text: String, sent: Bool = false) -> [Reference] {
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
            guard range.length > 0, let file = file(written),
                  isPaste(file) || (sent ? wasSent(file) : exists(file)) else { continue }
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

    /// A paste counts even once it is deleted (after `pasteDays`): the message had a picture,
    /// and the long path in its place would say less.
    private static func isPaste(_ file: URL) -> Bool {
        file.path.hasPrefix(PastedImage.pastesDirectory.path + "/")
    }

    private static func exists(_ file: URL) -> Bool {
        // Never wait on a disk that may be asleep or gone.
        !file.path.hasPrefix("/Volumes/") && !file.path.hasPrefix("/Network/")
            && FileManager.default.fileExists(atPath: file.path)
    }

    // MARK: What was sent

    private static let sentKey = "PcodePromptImagesSent"
    private static let maxSent = 500
    private static var sentPaths: [String] = UserDefaults.standard.stringArray(forKey: sentKey) ?? []

    /// Remember the files a message goes with. Whether one exists later says nothing: "save it
    /// to /tmp/shot.png" must not turn into a picture once the agent has.
    static func noteSent(_ text: String) {
        let paths = references(in: text).map(\.file).filter { !isPaste($0) }.map(\.path)
        guard !paths.isEmpty else { return }
        sentPaths = Array((sentPaths.filter { !paths.contains($0) } + paths).suffix(maxSent))
        UserDefaults.standard.set(sentPaths, forKey: sentKey)
    }

    private static func wasSent(_ file: URL) -> Bool { sentPaths.contains(file.path) }

    /// `text` with each picture's path as its label, where only words can be shown.
    static func displayText(_ text: String) -> String {
        let found = references(in: text, sent: true)
        guard !found.isEmpty else { return text }
        let out = NSMutableString(string: text)
        for reference in found.reversed() { out.replaceCharacters(in: reference.range, with: reference.label) }
        return out as String
    }

    /// The start of a prompt that way, for a line or two of it.
    static func excerpt(_ text: String) -> String { displayText(String(text.prefix(2_000))) }

    /// The same for a sent prompt as it is drawn. `prompt` is its source: the quotes in it no
    /// longer look like quotes in `text`.
    static func label(_ text: NSMutableAttributedString, of prompt: String, color: NSColor) {
        let numbers = Dictionary(references(in: prompt, sent: true).map { ($0.file, $0.label) }) { first, _ in first }
        guard !numbers.isEmpty else { return }
        for reference in references(in: text.string, sent: true).reversed() {
            guard let label = numbers[reference.file] else { continue }
            var attributes = text.attributes(at: reference.range.location, effectiveRange: nil)
            attributes[.link] = nil
            attributes[.underlineStyle] = nil
            attributes[.foregroundColor] = color
            text.replaceCharacters(
                in: reference.range, with: NSAttributedString(string: label, attributes: attributes))
        }
    }

    /// The pictures a sent prompt came with, in order, each once.
    static func files(in text: String) -> [URL] {
        var seen: Set<URL> = []
        return references(in: text, sent: true).map(\.file).filter { seen.insert($0).inserted }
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
    private static let height: CGFloat = 60
    private static let maxWidth: CGFloat = 160

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            let shown = shown
            HStack(spacing: 8) {
                ForEach(shown, id: \.file) { tile($0, among: shown.map(\.file)) }
            }
            // Room for the × that overlaps a corner.
            .padding(.top, 6)
            .padding(.trailing, 6)
        }
        .frame(height: Self.height + 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var shown: [PromptImages.Reference] {
        var seen: Set<Int> = []
        return session.draftImages.filter { seen.insert($0.number).inserted }
    }

    /// A file rewritten since it was last attached has a new shape.
    private static func version(_ file: URL) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        return "draft \((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    }

    private func tile(_ reference: PromptImages.Reference, among files: [URL]) -> some View {
        Thumbnail(
            file: reference.file, files: files, label: reference.label,
            ask: { session.addQuote($0) })
            .frame(
                width: ThumbnailSize.fitting(
                    [reference.file], of: Self.version(reference.file),
                    in: CGSize(width: Self.maxWidth, height: Self.height))[0].width,
                height: Self.height)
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
                        // Cut out of the picture, so it stands clear of whatever is there.
                        .background(Circle().fill(surfaceColors.background).padding(-1.5))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .offset(x: 5, y: -5)
                .help("Remove \(reference.label)")
                .accessibilityLabel("Remove \(reference.label)")
            }
    }
}
