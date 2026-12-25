import AppKit
import AVFoundation
import ImageIO
import Markdown
import SwiftUI

/// Keep the cached prose independent of the session directory. Only answer views turn
/// these annotations into previews; parsing Markdown never reads a file.
enum MarkdownImage {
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
                let scale = min(1, width / natural.width, MarkdownImage.maxHeight / natural.height)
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
            let measured = MarkdownImage.measure(files)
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
        // A video's size is inside its index, which takes AVFoundation longer to reach.
        _ = group.wait(timeout: .now() + .milliseconds(files.contains(where: isVideo) ? 200 : 50))
        return files.enumerated().map { Preview(file: $1, extent: answers[$0] ?? .unknown) }
    }

    static func naturalSize(_ file: URL) -> CGSize? {
        if isVideo(file) { return videoSize(file) }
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
        if isVideo(file) { return poster(file) }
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

    /// The first `limit` bytes of a regular image file on a local disk.
    private static func source(_ file: URL, limit: Int) -> CGImageSource? {
        guard ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "avif", "tiff", "tif", "bmp"]
                .contains(file.pathExtension.lowercased()),
              let (handle, size) = open(file, maxBytes: 32 * 1024 * 1024) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: min(limit, size)) else { return nil }
        return CGImageSourceCreateWithData(data as CFData, nil)
    }

    /// A regular file on a local disk, opened with its size. Don't feed a URL to ImageIO or
    /// AVFoundation, or wait on a pipe, if a path in an answer doesn't actually name one.
    private static func open(_ file: URL, maxBytes: Int) -> (FileHandle, Int)? {
        guard file.isFileURL, (file.host ?? "").isEmpty else { return nil }
        var volume = statfs()
        guard statfs(file.path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        let fd = Darwin.open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0,
              info.st_size > 0, info.st_size <= maxBytes,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        return (handle, Int(info.st_size))
    }

    // MARK: Videos

    /// A GUI Sandbox recording, or any other clip an answer shows. `WorkspacePreview` plays it.
    static func isVideo(_ file: URL) -> Bool {
        ["mp4", "m4v", "mov"].contains(file.pathExtension.lowercased())
    }

    static func video(_ file: URL) -> AVURLAsset? {
        guard let (handle, _) = open(file, maxBytes: 1024 * 1024 * 1024) else { return nil }
        try? handle.close()
        // A movie can point at other files or the network; read only this one.
        return AVURLAsset(url: file, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
        ])
    }

    private static func videoSize(_ file: URL) -> CGSize? {
        guard let track = video(file)?.tracks(withMediaType: .video).first else { return nil }
        let size = CGRect(origin: .zero, size: track.naturalSize).applying(track.preferredTransform).size
        return size.width > 0 && size.height > 0 ? size : nil
    }

    /// The first frame with a play button on it.
    private static func poster(_ file: URL) -> CGImage? {
        guard let asset = video(file) else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1600, height: 1600)
        guard let frame = try? generator.copyCGImage(at: .zero, actualTime: nil),
              let context = CGContext(
                data: nil, width: frame.width, height: frame.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
        context.draw(frame, in: bounds)
        let radius = min(bounds.width, bounds.height) * 0.09
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        context.setFillColor(CGColor(gray: 0, alpha: 0.6))
        context.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.move(to: CGPoint(x: center.x - radius * 0.32, y: center.y + radius * 0.48))
        context.addLine(to: CGPoint(x: center.x - radius * 0.32, y: center.y - radius * 0.48))
        context.addLine(to: CGPoint(x: center.x + radius * 0.52, y: center.y))
        context.fillPath()
        return context.makeImage()
    }
}

/// An image in an answer; clicking enlarges it. The row sizes it before it is decoded, so the
/// text below never moves. A reused row drops its buttons, so a late decode can never paint a
/// different answer.
final class MarkdownImageButton: NSButton {
    private static let decoder = DispatchQueue(label: "pcode.markdown-images", qos: .userInitiated)
    let preview: MarkdownImage.Preview
    var file: URL { preview.file }

    init(preview: MarkdownImage.Preview) {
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
            let thumbnail = MarkdownImage.thumbnail(file)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isEnabled = true
                guard let thumbnail else { return self.showUnavailable() }
                self.image = NSImage(cgImage: thumbnail, size: .zero)
                self.imagePosition = .imageOnly
                let verb = MarkdownImage.isVideo(file) ? "Play" : "Enlarge"
                self.setAccessibilityLabel("\(verb) \(file.lastPathComponent)")
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func showUnavailable() {
        title = "Preview unavailable. Copy path: \(file.path)"
        contentTintColor = .linkColor
    }

    @objc private func openImage() {
        if image != nil, WorkspacePreview.quickLook(file, from: self) { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(file.path, forType: .string)
        title = "Path copied: \(file.path)"
        image = nil
        imagePosition = .noImage
    }
}

struct AnswerImage: NSViewRepresentable {
    let preview: MarkdownImage.Preview

    func makeNSView(context: Context) -> MarkdownImageButton { MarkdownImageButton(preview: preview) }
    func updateNSView(_ view: MarkdownImageButton, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownImageButton, context: Context) -> CGSize? {
        // Never the button's own size, which is the decoded image's, up to 1600 points wide.
        let width = proposal.width.flatMap { $0.isFinite ? max(1, $0) : nil }
        return preview.size(fitting: width ?? 480)
    }
}
