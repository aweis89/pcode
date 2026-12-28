import AppKit

/// The pictures a prompt names by path, as `pcode.prompt_images` finds them. The path stays in
/// the text, so drafts, history, forks and the host see what they always did. The editor draws
/// it as an icon, and the sent prompt leaves it out where the sentence reads without it: both
/// show the picture itself.
enum PromptImages {
    struct Reference: Equatable, Identifiable {
        /// The path as written, with its quotes.
        let range: NSRange
        let file: URL
        /// Counted from one; a picture named twice keeps its number.
        let number: Int
        /// The number, when there are others to tell it from.
        var mark = ""

        var id: Int { range.location }
        var label: String { mark.isEmpty ? "Image" : "Image \(mark)" }
    }

    /// `pcode.images.IMAGE_SUFFIXES`.
    private static let suffixes: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]
    /// `pcode.prompt_images._TOKEN`, `_FENCE` and `_QUOTE`.
    private static let token = try! NSRegularExpression(
        pattern: #"(?<!\S)"([^"\n]+)"(?=[\s.,;:!?)\]]|$)|(?<!\S)'([^'\n]+)'(?=[\s.,;:!?)\]]|$)|((?:\\.|\S)+)"#)
    static let unread = try! NSRegularExpression(
        pattern: #"^(```|~~~)[\s\S]*?^\1|^ {0,3}>.*$"#, options: .anchorsMatchLines)
    private static let wrapping = CharacterSet(charactersIn: "`<([{*_\"'")
    private static let trailing = CharacterSet(charactersIn: "`>)]}.,;:!?*_\"'")
    /// Longer than anyone types: a pasted log is not worth searching on every key.
    static let maxLength = 20_000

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
        if numbers.count > 1 {
            for index in references.indices { references[index].mark = "\(references[index].number)" }
        }
        return references
    }

    /// What to leave out of `text` when its pictures all stand together before or after the
    /// words, with the space between. Nil when one has words on both sides, or punctuation.
    private static func apart(_ references: [Reference], in text: NSString) -> NSRange? {
        guard let first = references.first, let last = references.last else { return nil }
        let space = CharacterSet.whitespacesAndNewlines
        func words(_ start: Int, _ end: Int) -> String {
            text.substring(with: NSRange(location: start, length: end - start))
        }
        for (one, next) in zip(references, references.dropFirst())
        where !words(NSMaxRange(one.range), next.range.location).trimmingCharacters(in: space).isEmpty { return nil }
        let before = words(0, first.range.location), after = words(NSMaxRange(last.range), text.length)
        if before.trimmingCharacters(in: space).isEmpty {
            // "(picture), and" would leave its comma behind.
            guard after.first?.isWhitespace != false else { return nil }
            let gap = after.prefix(while: \.isWhitespace).utf16.count
            return NSRange(location: first.range.location, length: NSMaxRange(last.range) + gap - first.range.location)
        }
        guard after.trimmingCharacters(in: space).isEmpty, before.last?.isWhitespace == true else { return nil }
        let gap = before.reversed().prefix(while: \.isWhitespace).reduce(0) { $0 + String($1).utf16.count }
        return NSRange(location: first.range.location - gap, length: NSMaxRange(last.range) - first.range.location + gap)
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

    /// `text` with each picture's path and each line reference as its label, where only words can
    /// be shown. Pictures beside the words are left out, unless there are no words or
    /// `namesAllImages`.
    static func displayText(_ text: String, namesAllImages: Bool = false) -> String {
        let images = references(in: text, sent: true)
        let whole = text as NSString
        let apart = namesAllImages ? nil : apart(images, in: whole).flatMap {
            whole.replacingCharacters(in: $0, with: "").allSatisfy(\.isWhitespace) ? nil : $0
        }
        let found = (apart.map { [($0, "")] } ?? images.map { ($0.range, $0.label) })
            + LineReference.mentions(in: text).map { ($0.range, $0.reference.label) }
        guard !found.isEmpty else { return text }
        let out = NSMutableString(string: text)
        for (range, label) in found.sorted(by: { $0.0.location > $1.0.location }) {
            out.replaceCharacters(in: range, with: label)
        }
        return out as String
    }

    /// The start of a prompt that way, for a line or two of it.
    static func excerpt(_ text: String) -> String { displayText(String(text.prefix(2_000))) }

    /// The same for a sent prompt as it is drawn, above its pictures: `text` is left empty when
    /// they are all there is. `prompt` is its source: the quotes in it no longer look like quotes
    /// in `text`.
    static func label(_ text: NSMutableAttributedString, of prompt: String, color: NSColor, picturesShown: Bool) {
        let numbers = Dictionary(references(in: prompt, sent: true).map { ($0.file, $0.label) }) { first, _ in first }
        guard !numbers.isEmpty else { return }
        // What was typed, apart from the messages it quotes: a path in those is not a picture sent.
        var typed: [NSRange] = []
        text.enumerateAttribute(.pcodeBlockquoteDepth, in: NSRange(location: 0, length: text.length)) { depth, range, _ in
            if depth == nil { typed.append(range) }
        }
        for run in typed.reversed() {
            let words = (text.string as NSString).substring(with: run)
            let found = references(in: words, sent: true).filter { numbers[$0.file] != nil }
            if picturesShown, let apart = apart(found, in: words as NSString) {
                let isLast = NSMaxRange(run) == text.length
                text.deleteCharacters(in: NSRange(location: run.location + apart.location, length: apart.length))
                while isLast, text.string.last?.isWhitespace == true {
                    text.deleteCharacters(in: (text.string as NSString).rangeOfComposedCharacterSequence(at: text.length - 1))
                }
                continue
            }
            for reference in found.reversed() {
                guard let label = numbers[reference.file] else { continue }
                let range = NSRange(location: run.location + reference.range.location, length: reference.range.length)
                var attributes = text.attributes(at: range.location, effectiveRange: nil)
                attributes[.link] = nil
                attributes[.underlineStyle] = nil
                attributes[.foregroundColor] = color
                text.replaceCharacters(in: range, with: NSAttributedString(string: label, attributes: attributes))
            }
        }
    }

    /// The pictures a sent prompt came with, in order, each once.
    static func files(in text: String) -> [URL] {
        var seen: Set<URL> = []
        return references(in: text, sent: true).map(\.file).filter { seen.insert($0).inserted }
    }

    // MARK: Pill in the editor

    static let imageSymbol = "photo"
    static let linesSymbol = "chevron.left.forwardslash.chevron.right"

    static func symbol(_ name: String, size: CGFloat, color: NSColor) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .medium)
                .applying(.init(paletteColors: [color])))
    }

    /// The icon standing in for a path in the editor, with its `label` if it has one.
    static func pill(_ label: String, symbol name: String, font: NSFont, accent: NSColor) -> NSTextAttachment {
        let words = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: max(10, font.pointSize - 1.5), weight: .medium), .foregroundColor: accent,
        ])
        let symbol = symbol(name, size: max(9, font.pointSize - 3.5), color: accent)
        let text = words.size(), icon = symbol?.size ?? .zero
        let height = ceil(font.ascender - font.descender)
        let labelWidth = label.isEmpty ? 0 : 4 + text.width
        let size = CGSize(width: ceil(6 + icon.width + labelWidth + 6), height: height)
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
