import AppKit
import ImageIO
import Markdown
import SwiftUI

/// Keep the cached prose independent of the session directory. Only answer views turn
/// these annotations into previews; parsing Markdown never reads a file.
enum PCodeMarkdownImage {
    static let pathKey = NSAttributedString.Key("PCodeMarkdownImagePath")

    static func localPath(_ source: String) -> String? {
        guard let parts = URLComponents(string: source), parts.host == nil || parts.host == "",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.scheme == nil || parts.scheme?.lowercased() == "file" else { return nil }
        let path = parts.path
        guard !path.isEmpty, !path.hasPrefix("//"), !path.contains("\0"),
              parts.scheme == nil || path.hasPrefix("/") else { return nil }
        return path
    }

    static func files(in text: NSAttributedString, directory: String?) -> [URL] {
        var files: [URL] = []
        text.enumerateAttribute(pathKey, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            guard let path = value as? String else { return }
            let absolute: String
            if path.hasPrefix("/") {
                absolute = path
            } else if path.hasPrefix("~/") {
                absolute = NSHomeDirectory() + path.dropFirst()
            } else if let directory, directory.hasPrefix("/") {
                absolute = (directory as NSString).appendingPathComponent(path)
            } else {
                return
            }
            files.append(URL(fileURLWithPath: absolute, isDirectory: false))
        }
        return files
    }

    // MARK: Layout

    /// Space between an image and the text or image above it in the same row.
    static let gap: CGFloat = 6
    /// Tall images shrink to this, so a phone screenshot doesn't fill the window.
    static let maxHeight: CGFloat = 420
    /// What a row not laid out yet allows for each image.
    static let estimatedHeight: CGFloat = 288 + gap

    /// The source of `paragraph` cut so each line holding only local images stands alone, or
    /// `nil` when there is nothing to cut. An image then shows where it was written instead of
    /// after the whole paragraph (`**Before**`, image, `**After**`, image).
    static func pieces(of paragraph: Paragraph, lines: [Substring], referenceDefinitions: String) -> [String]? {
        guard let range = paragraph.range else { return nil }
        let first = range.lowerBound.line - 1
        let last = range.upperBound.line - 1
        guard first >= 0, last > first, last < lines.count else { return nil }

        // cmark's inline positions drift after a hard break, so find the lines by parsing each
        // alone, then check the paragraph has as many: one inside `**…**` or a code span isn't
        // an image line of its own.
        let imageLines = Set((first...last).filter { index in
            guard lines[index].drop(while: \.isWhitespace).hasPrefix("![") else { return false }
            let line = Document(parsing: withoutHardBreak(lines[index]) + "\n\n" + referenceDefinitions)
            return (line.child(at: 0) as? Paragraph).map { imageLineCount($0) == 1 } ?? false
        })
        guard !imageLines.isEmpty, imageLines.count == imageLineCount(paragraph) else { return nil }

        var pieces: [String] = []
        var text: [Substring] = []
        func endText() {
            if !text.isEmpty { pieces.append(String(text.joined(separator: "\n").drop(while: \.isWhitespace))) }
            text.removeAll()
        }
        for index in first...last {
            // The break a backslash asked for is now the gap between two rows.
            let meetsImage = imageLines.contains(index + 1) || imageLines.contains(index)
            let line = meetsImage && index < last ? withoutHardBreak(lines[index]) : lines[index]
            if imageLines.contains(index) {
                endText()
                pieces.append(String(line))
            } else {
                text.append(line)
            }
        }
        endText()
        // Text that only reads as a paragraph where it was ("2. Then") would turn into a list.
        let stayParagraphs = pieces.allSatisfy { piece in
            let document = Document(parsing: piece + "\n\n" + referenceDefinitions)
            return document.childCount == 1 && document.child(at: 0) is Paragraph
        }
        return stayParagraphs ? pieces : nil
    }

    private static func withoutHardBreak(_ line: Substring) -> Substring {
        line.reversed().prefix(while: { $0 == "\\" }).count % 2 == 1 ? line.dropLast() : line
    }

    /// How many of the paragraph's lines hold local images and nothing else.
    private static func imageLineCount(_ paragraph: Paragraph) -> Int {
        paragraph.children.split { $0 is SoftBreak || $0 is LineBreak }.filter { line in
            var hasImage = false
            for node in line {
                if let image = node as? Markdown.Image, localPath(image.source ?? "") != nil {
                    hasImage = true
                } else if (node as? Markdown.Text)?.string.allSatisfy(\.isWhitespace) != true {
                    return false
                }
            }
            return hasImage
        }.count
    }

    /// One image as laid out: how big it is, or that it can't be shown.
    struct Preview: Hashable {
        enum Extent: Hashable {
            /// Points at natural size.
            case size(CGSize)
            /// Slow to answer (an asleep disk, a permission prompt): hold a standard slot.
            case unknown
            /// Missing, not an image, or not on a local disk.
            case unavailable
        }

        let file: URL
        let extent: Extent

        func size(fitting width: CGFloat) -> CGSize {
            switch extent {
            case .size(let natural):
                let scale = min(1, width / natural.width, PCodeMarkdownImage.maxHeight / natural.height)
                return CGSize(
                    width: max(1, (natural.width * scale).rounded()),
                    height: max(1, (natural.height * scale).rounded()))
            case .unknown: return CGSize(width: width, height: 288)
            case .unavailable: return CGSize(width: width, height: 20)
            }
        }
    }

    /// The sizes each row's images were first laid out with. A file can appear, change shape or
    /// go away later; a row already in the transcript must not change height because of it. A
    /// later answer showing the same path measures it afresh.
    @MainActor final class Previews {
        private var rows: [String: [Preview]] = [:]

        func callAsFunction(_ files: [URL], row: String) -> [Preview] {
            guard !files.isEmpty else { return [] }
            if let known = rows[row], known.map(\.file) == files { return known }
            let measured = PCodeMarkdownImage.measure(files)
            rows[row] = measured
            return measured
        }
    }

    /// Whether `text` is nothing but the alt text of `images`, all of which can be shown. A
    /// linked image keeps its text, which is the only way to follow the link.
    static func replacesText(_ text: NSAttributedString, with images: [Preview]) -> Bool {
        guard !images.isEmpty, images.allSatisfy({ $0.extent != .unavailable }) else { return false }
        var onlyImages = true
        var count = 0
        text.enumerateAttribute(pathKey, in: NSRange(location: 0, length: text.length)) { value, range, stop in
            if value != nil {
                count += 1
                onlyImages = text.attribute(.link, at: range.location, effectiveRange: nil) == nil
            } else {
                onlyImages = (text.string as NSString).substring(with: range).allSatisfy(\.isWhitespace)
            }
            if !onlyImages { stop.pointee = true }
        }
        return onlyImages && count == images.count
    }

    // MARK: Reading files

    /// Read the images' sizes from their headers, so the row has its final height from the
    /// start. The reads run off the main thread and share one capped wait, so a stuck volume
    /// costs a row one short pause.
    fileprivate static func measure(_ files: [URL]) -> [Preview] {
        final class Answers: @unchecked Sendable {
            private let lock = NSLock()
            private var extents: [Int: Preview.Extent] = [:]
            subscript(index: Int) -> Preview.Extent? {
                get { lock.withLock { extents[index] } }
                set { lock.withLock { extents[index] = newValue } }
            }
        }
        let answers = Answers()
        let group = DispatchGroup()
        for (index, file) in files.enumerated() {
            DispatchQueue.global(qos: .userInteractive).async(group: group) {
                answers[index] = naturalSize(file).map { .size($0) } ?? .unavailable
            }
        }
        _ = group.wait(timeout: .now() + .milliseconds(50))
        return files.enumerated().map { Preview(file: $1, extent: answers[$0] ?? .unknown) }
    }

    static func naturalSize(_ file: URL) -> CGSize? {
        // Nearly every format has its size near the start; the rest need the whole file.
        for limit in [256 * 1024, Int.max] {
            guard let source = source(file, limit: limit) else { return nil }
            guard let pixels = pixelSize(source) else { continue }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            // macOS marks Retina screenshots as 144 dpi: two pixels to the point.
            let scale: CGFloat = (properties?[kCGImagePropertyDPIWidth] as? Double).map { abs($0 - 144) < 1 } == true ? 2 : 1
            let isSideways = (5...8).contains(properties?[kCGImagePropertyOrientation] as? Int ?? 1)
            return isSideways
                ? CGSize(width: pixels.height / scale, height: pixels.width / scale)
                : CGSize(width: pixels.width / scale, height: pixels.height / scale)
        }
        return nil
    }

    /// Decode a bounded first frame. Call it off the UI thread.
    static func thumbnail(_ file: URL) -> CGImage? {
        guard let source = source(file, limit: .max), pixelSize(source) != nil else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
        ] as CFDictionary)
    }

    private static func pixelSize(_ source: CGImageSource) -> CGSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64_000_000 / height else { return nil }
        return CGSize(width: width, height: height)
    }

    /// The first `limit` bytes of a regular image file on a local disk. Don't feed a URL to
    /// ImageIO or wait on a pipe if a path in an answer doesn't actually name one.
    private static func source(_ file: URL, limit: Int) -> CGImageSource? {
        guard file.isFileURL, (file.host ?? "").isEmpty,
              ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "avif", "tiff", "tif", "bmp"]
                .contains(file.pathExtension.lowercased()) else { return nil }
        var volume = statfs()
        guard statfs(file.path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0,
              info.st_size > 0, info.st_size <= 32 * 1024 * 1024,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              let data = try? handle.read(upToCount: min(limit, Int(info.st_size))) else { return nil }
        return CGImageSourceCreateWithData(data as CFData, nil)
    }
}

/// An image in an answer; clicking enlarges it. The row sizes it before it is decoded, so the
/// text below never moves. A reused row drops its buttons, so a late decode can never paint a
/// different answer.
final class PCodeMarkdownImageButton: NSButton {
    private static let decoder = DispatchQueue(label: "pcode.markdown-images", qos: .userInitiated)
    let preview: PCodeMarkdownImage.Preview
    var file: URL { preview.file }

    init(preview: PCodeMarkdownImage.Preview) {
        self.preview = preview
        super.init(frame: .zero)
        isBordered = false
        // A slot held before the size was known must not blow an icon up to fill it.
        imageScaling = preview.extent == .unknown ? .scaleProportionallyDown : .scaleProportionallyUpOrDown
        alignment = .left
        lineBreakMode = .byTruncatingMiddle
        title = ""
        toolTip = file.path
        target = self
        action = #selector(openImage)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        guard preview.extent != .unavailable else {
            showUnavailable()
            return
        }
        isEnabled = false
        Self.decoder.async { [weak self, file = preview.file] in
            guard self != nil else { return }
            let thumbnail = PCodeMarkdownImage.thumbnail(file)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isEnabled = true
                guard let thumbnail else { return self.showUnavailable() }
                self.image = NSImage(cgImage: thumbnail, size: .zero)
                self.imagePosition = .imageOnly
                self.setAccessibilityLabel("Enlarge \(file.lastPathComponent)")
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func showUnavailable() {
        title = "Preview unavailable. Copy path: \(file.path)"
        contentTintColor = .linkColor
    }

    @objc private func openImage() {
        if image != nil, PCodeWorkspacePreview.quickLook(file, from: self) { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(file.path, forType: .string)
        title = "Path copied: \(file.path)"
        image = nil
        imagePosition = .noImage
    }
}

struct PCodeAnswerImage: NSViewRepresentable {
    let preview: PCodeMarkdownImage.Preview

    func makeNSView(context: Context) -> PCodeMarkdownImageButton { PCodeMarkdownImageButton(preview: preview) }
    func updateNSView(_ view: PCodeMarkdownImageButton, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PCodeMarkdownImageButton, context: Context) -> CGSize? {
        // Never the button's own size, which is the decoded image's, up to 1600 points wide.
        let width = proposal.width.flatMap { $0.isFinite ? max(1, $0) : nil }
        return preview.size(fitting: width ?? 480)
    }
}
