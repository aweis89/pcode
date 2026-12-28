import AppKit
import AVFoundation
import ImageIO
import Markdown
import PDFKit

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
    /// One grown in place may be this tall, enough for a phone screenshot or a page.
    static let maxExpandedHeight: CGFloat = 1200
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

    /// The shape of a card standing in for a file with no picture: a sound, or a document
    /// only Quick Look can show.
    static let cardSize = CGSize(width: 420, height: 56)

    /// `natural` as large as fits `bounds`. Screenshots hold two pixels to the point and a
    /// diagram's text is often small, so anything but an icon may grow to twice its size.
    static func enlarged(_ natural: CGSize, in bounds: CGSize) -> CGSize {
        let most: CGFloat = max(natural.width, natural.height) >= 200 ? 2 : 1
        return scaled(natural, by: min(most, bounds.width / natural.width, bounds.height / natural.height))
    }

    private static func scaled(_ size: CGSize, by scale: CGFloat) -> CGSize {
        CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }

    /// One image as laid out: how big it is, or that it can't be shown.
    struct Preview: Hashable {
        enum Extent: Hashable {
            /// Points at natural size.
            case size(CGSize)
            /// No picture of its own; see `cardSize`.
            case card
            /// Slow to answer (an asleep disk, a permission prompt): hold a standard slot.
            case unknown
            /// Missing, not an image, or not on a local disk.
            case unavailable
        }

        let file: URL
        let extent: Extent
        /// The reader grew it in place.
        var isExpanded = false

        /// A clip's controls have their place under it from the start, so playing it moves nothing.
        var barHeight: CGFloat {
            guard Kind(file) == .video, extent != .unavailable else { return 0 }
            return MediaPlayerBar.height
        }

        func size(fitting width: CGFloat) -> CGSize {
            var size = pictureSize(fitting: width)
            size.height += barHeight
            return size
        }

        private func pictureSize(fitting width: CGFloat) -> CGSize {
            switch extent {
            case .size(let natural):
                if isExpanded {
                    return MarkdownImage.enlarged(
                        natural, in: CGSize(width: width, height: MarkdownImage.maxExpandedHeight))
                }
                return MarkdownImage.scaled(
                    natural, by: min(1, width / natural.width, MarkdownImage.maxHeight / natural.height))
            case .card: return CGSize(width: min(width, MarkdownImage.cardSize.width), height: MarkdownImage.cardSize.height)
            case .unknown: return CGSize(width: width, height: 288)
            case .unavailable: return CGSize(width: width, height: 20)
            }
        }

        /// Whether growing it in place would show it noticeably bigger.
        func canExpand(fitting width: CGFloat, expandedWidth: CGFloat? = nil) -> Bool {
            var small = self, large = self
            small.isExpanded = false
            large.isExpanded = true
            return large.size(fitting: expandedWidth ?? width).width > small.size(fitting: width).width * 1.1
        }

        func isSameMedia(as other: Preview) -> Bool { file == other.file && extent == other.extent }
    }

    /// The sizes each row's images were first laid out with. A file can appear, change shape or
    /// go away later; a row already in the transcript must not change height because of it. A
    /// later answer showing the same path measures it afresh.
    @MainActor final class Previews {
        private var rows: [String: [Preview]] = [:]
        /// How the reader chose to see a comparison, by row.
        private(set) var chosenLayouts: [String: ComparisonLayout] = [:]
        /// How each was first drawn. Resizing the window must not swap one view for another.
        private var firstLayouts: [String: (spec: ComparisonSpec, layout: ComparisonLayout)] = [:]

        func callAsFunction(_ files: [URL], row: String) -> [Preview] {
            guard !files.isEmpty else { return [] }
            if let known = rows[row], known.map(\.file) == files { return known }
            let measured = MarkdownImage.measure(files)
            rows[row] = measured
            return measured
        }

        /// A comparison's pictures as first measured, nil for one that can't be shown.
        func sizes(in figure: TranscriptFigure, row: String) -> [CGSize?] {
            guard case .comparison(let spec) = figure else { return [] }
            return self(spec.files, row: row).map { preview in
                if case .size(let size) = preview.extent { return size }
                return nil
            }
        }

        /// `isDrawn` keeps the answer for the row; measuring ahead must not settle it.
        func layout(of figure: TranscriptFigure, row: String, width: CGFloat, isDrawn: Bool) -> ComparisonLayout {
            guard case .comparison(let spec) = figure else { return .slider }
            let sizes = sizes(in: figure, row: row)
            if chosenLayouts[row] == nil, let first = firstLayouts[row], first.spec == spec { return first.layout }
            let layout = ComparisonView.layout(for: spec, sizes: sizes, width: width, chosen: chosenLayouts[row])
            if isDrawn, chosenLayouts[row] == nil { firstLayouts[row] = (spec, layout) }
            return layout
        }

        /// Keep the reader's choice. Returns whether the row looks different for it.
        func choose(_ layout: ComparisonLayout, row: String) -> Bool {
            let shown = chosenLayouts[row] ?? firstLayouts[row]?.layout
            chosenLayouts[row] = layout
            return shown != layout
        }

        /// Drop an automatic layout override so the row falls back to its initial layout.
        func clearChosen(row: String) {
            chosenLayouts.removeValue(forKey: row)
        }

        func toggleExpanded(_ index: Int, row: String) {
            guard rows[row]?.indices.contains(index) == true else { return }
            rows[row]?[index].isExpanded.toggle()
        }
    }

    /// Whether a prose row's Markdown is local pictures, clips and the like, with no words.
    static func isOnlyMedia(_ markdown: String, referenceDefinitions: String) -> Bool {
        guard markdown.contains("![") else { return false }
        let document = Document(parsing: markdown + "\n\n" + referenceDefinitions)
        guard document.childCount == 1, let paragraph = document.child(at: 0) as? Paragraph else { return false }
        let lines = paragraph.children.split { $0 is SoftBreak || $0 is LineBreak }
        return !lines.isEmpty && imageLineCount(paragraph) == lines.count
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
        zip(files, answers(for: files, extent)).map { file, extent in
            // A card is the same size whatever is in the file, so being slow changes nothing.
            let isCard = [.audio, .other].contains(Kind(file))
            return Preview(file: file, extent: extent ?? (isCard ? .card : .unknown))
        }
    }

    /// The pictures' sizes in pixels, read the same way; nil for one that can't be read in time.
    static func pixelSizes(_ files: [URL]) -> [CGSize?] {
        answers(for: files, pixelSize(of:)).map { $0 ?? nil }
    }

    private final class Answers<Answer>: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int: Answer] = [:]
        subscript(index: Int) -> Answer? {
            get { lock.withLock { values[index] } }
            set { lock.withLock { values[index] = newValue } }
        }
    }

    private static func answers<Answer>(for files: [URL], _ read: @escaping (URL) -> Answer) -> [Answer?] {
        let answers = Answers<Answer>()
        let group = DispatchGroup()
        for (index, file) in files.enumerated() {
            DispatchQueue.global(qos: .userInteractive).async(group: group) {
                answers[index] = read(file)
            }
        }
        // A video's size is inside its index, which takes AVFoundation longer to reach.
        let isSlow = files.contains { [.video, .audio, .pdf].contains(Kind($0)) }
        _ = group.wait(timeout: .now() + .milliseconds(isSlow ? 200 : 50))
        return files.indices.map { answers[$0] }
    }

    /// How a file is shown, by its extension; reading it can still find it is no such thing.
    enum Kind {
        case image, vector, video, audio, pdf
        /// An HTML file, which `WebPage` draws and runs.
        case page
        /// Nothing we draw: named on a card, and opened with Quick Look.
        case other

        init(_ file: URL) {
            switch file.pathExtension.lowercased() {
            case "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "avif", "tiff", "tif", "bmp": self = .image
            case "svg": self = .vector
            case "mp4", "m4v", "mov": self = .video
            case "mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "caf": self = .audio
            case "pdf": self = .pdf
            case "html", "htm": self = .page
            default: self = .other
            }
        }

        var plays: Bool { self == .video || self == .audio }
    }

    private static func extent(_ file: URL) -> Preview.Extent {
        switch Kind(file) {
        case .image, .vector, .video, .pdf, .page: return naturalSize(file).map { .size($0) } ?? .unavailable
        case .audio: return player(file)?.tracks(withMediaType: .audio).isEmpty == false ? .card : .unavailable
        case .other: return isLocalFile(file) ? .card : .unavailable
        }
    }

    static func naturalSize(_ file: URL) -> CGSize? {
        switch Kind(file) {
        case .image: return imageSize(file).map { CGSize(width: $0.pixels.width / $0.scale, height: $0.pixels.height / $0.scale) }
        case .vector: return vectorData(file).flatMap(vector)?.size
        case .video: return videoSize(file)
        case .pdf: return document(file)?.page(at: 0).flatMap(pageSize)
        case .page: return isPageFile(file) ? WebPage.size(of: file) : nil
        case .audio, .other: return nil
        }
    }

    /// A picture's size in pixels, as displayed. A drawing has none, so what a Retina screen gives it.
    static func pixelSize(of file: URL) -> CGSize? {
        if Kind(file) == .image { return imageSize(file)?.pixels }
        return naturalSize(file).map { CGSize(width: $0.width * 2, height: $0.height * 2) }
    }

    private static func imageSize(_ file: URL) -> (pixels: CGSize, scale: CGFloat)? {
        // Nearly every format has its size near the start; the rest need the whole file.
        for limit in [256 * 1024, Int.max] {
            guard let source = source(file, limit: limit) else { return nil }
            guard let pixels = pixelSize(source) else { continue }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            // macOS marks Retina screenshots as 144 dpi: two pixels to the point.
            let scale: CGFloat = (properties?[kCGImagePropertyDPIWidth] as? Double).map { abs($0 - 144) < 1 } == true ? 2 : 1
            let isSideways = (5...8).contains(properties?[kCGImagePropertyOrientation] as? Int ?? 1)
            return (isSideways ? CGSize(width: pixels.height, height: pixels.width) : pixels, scale)
        }
        return nil
    }

    /// Decode a bounded still: the image, a video's first frame, a PDF's first page, a web
    /// page once it has drawn itself. Call it off the UI thread.
    static func thumbnail(_ file: URL, maxPixels: Int = 1600) -> CGImage? {
        switch Kind(file) {
        case .image:
            guard let source = source(file, limit: .max), pixelSize(source) != nil else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            ] as CFDictionary)
        case .vector:
            guard let data = vectorData(file), let image = vector(data) else { return nil }
            let scale = CGFloat(maxPixels) / max(image.size.width, image.size.height)
            let pixels = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            switch SVGRenderer.drawAndWait(data, pixels: pixels) {
            case .success(let drawn): return drawn
            case .failure(.tooMuch): return nil
            case .failure(.unreadable): break
            }
            // AppKit forgives more. Without its arrowheads, but there.
            return draw(image.size, maxPixels: maxPixels) { image.draw(in: CGRect(origin: .zero, size: image.size)) }
        case .video:
            return frame(of: file, at: .zero, maxPixels: maxPixels)
        case .pdf:
            guard let document = document(file), let page = document.page(at: 0), let size = pageSize(page)
            else { return nil }
            // A page can't be drawn once its document is gone, and it doesn't keep it.
            return withExtendedLifetime(document) {
                draw(size, maxPixels: maxPixels) {
                    guard let context = NSGraphicsContext.current?.cgContext else { return }
                    context.setFillColor(.white)
                    context.fill(CGRect(origin: .zero, size: size))
                    page.draw(with: .cropBox, to: context)
                }
            }
        case .page: return WebPage.picture(of: file)
        case .audio, .other: return nil
        }
    }

    /// Run `body`, which draws at `size` points, into a bitmap `maxPixels` on its longer side.
    private static func draw(_ size: CGSize, maxPixels: Int, _ body: () -> Void) -> CGImage? {
        let scale = CGFloat(maxPixels) / max(size.width, size.height)
        guard let context = CGContext(
            data: nil, width: max(1, Int(size.width * scale)), height: max(1, Int(size.height * scale)),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        body()
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /// The bytes of an image that moves, or nil for a still one.
    static func animation(_ file: URL) -> Data? {
        guard Kind(file) == .image, let data = data(file, limit: .max, maxBytes: maxImageBytes),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 1, pixelSize(source) != nil,
              // The pages of a TIFF and the sizes in a HEIC are not frames.
              let type = CGImageSourceGetType(source) as String?,
              ["com.compuserve.gif", "public.png", "org.webmproject.webp"].contains(type) else { return nil }
        return data
    }

    /// How light the drawn part of a see-through image is (0 to 1), or nil for one that covers
    /// its whole frame. Black lines on nothing disappear in a dark transcript.
    static func inkLightness(_ image: CGImage) -> CGFloat? {
        guard ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) else { return nil }
        let side = 48
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var ink = 0.0, light = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            ink += Double(pixels[index + 3])
            light += 0.2126 * Double(pixels[index]) + 0.7152 * Double(pixels[index + 1])
                + 0.0722 * Double(pixels[index + 2])
        }
        guard ink > 0, ink < Double(side * side * 255) * 0.9 else { return nil }
        return light / ink
    }

    private static func pixelSize(_ source: CGImageSource) -> CGSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64_000_000 / height else { return nil }
        return CGSize(width: width, height: height)
    }

    private static let maxImageBytes = 32 * 1024 * 1024

    /// A PNG's own bytes, or another picture made into one, for the pasteboard.
    static func png(_ file: URL) -> Data? {
        if file.pathExtension.lowercased() == "png" { return data(file, limit: .max, maxBytes: maxImageBytes) }
        guard [.image, .vector].contains(Kind(file)) else { return nil }
        return thumbnail(file, maxPixels: 4096).flatMap {
            NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:])
        }
    }

    private static func source(_ file: URL, limit: Int) -> CGImageSource? {
        data(file, limit: limit, maxBytes: maxImageBytes).flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
    }

    private static func vectorData(_ file: URL) -> Data? { data(file, limit: .max, maxBytes: 8 * 1024 * 1024) }

    /// An SVG as AppKit reads it, which is quick and says how large it is. AppKit leaves out
    /// arrowheads, so `SVGRenderer` draws the picture. Neither runs scripts or loads anything.
    private static func vector(_ data: Data) -> NSImage? {
        guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
        return image
    }

    private static let maxPageBytes = 64 * 1024 * 1024

    static func isPageFile(_ file: URL) -> Bool { isLocalFile(file, maxBytes: maxPageBytes) }

    static func pageData(_ file: URL) -> Data? { data(file, limit: .max, maxBytes: maxPageBytes) }

    static func document(_ file: URL) -> PDFDocument? {
        guard isLocalFile(file, maxBytes: 256 * 1024 * 1024), let document = PDFDocument(url: file),
              !document.isLocked, document.pageCount > 0 else { return nil }
        return document
    }

    private static func pageSize(_ page: PDFPage) -> CGSize? {
        let box = page.bounds(for: .cropBox).size
        guard box.width > 0, box.height > 0 else { return nil }
        return page.rotation % 180 == 0 ? box : CGSize(width: box.height, height: box.width)
    }

    /// The first `limit` bytes of a regular file on a local disk.
    private static func data(_ file: URL, limit: Int, maxBytes: Int) -> Data? {
        guard let (handle, size) = open(file, maxBytes: maxBytes) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: min(limit, size))
    }

    static func isLocalFile(_ file: URL, maxBytes: Int = .max) -> Bool {
        guard let (handle, _) = open(file, maxBytes: maxBytes) else { return false }
        try? handle.close()
        return true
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

    // MARK: Video and sound

    /// A clip or a sound, ready to play.
    static func player(_ file: URL) -> AVURLAsset? {
        guard isLocalFile(file, maxBytes: 4 * 1024 * 1024 * 1024) else { return nil }
        // A movie can point at other files or the network; read only this one.
        return AVURLAsset(url: file, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
        ])
    }

    private static func videoSize(_ file: URL) -> CGSize? {
        guard let track = player(file)?.tracks(withMediaType: .video).first else { return nil }
        let size = CGRect(origin: .zero, size: track.naturalSize).applying(track.preferredTransform).size
        return size.width > 0 && size.height > 0 ? size : nil
    }

    static func frame(of file: URL, at time: CMTime, maxPixels: Int) -> CGImage? {
        guard let asset = player(file) else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixels, height: maxPixels)
        // The frame on screen, not the nearest one that is quick to reach.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        if let exact = try? generator.copyCGImage(at: time, actualTime: nil) { return exact }
        // A clip cut from another often starts a moment before its first frame. Ask for that one
        // exactly: with a tolerance, AVFoundation may pick one from seconds later.
        guard let first = asset.tracks(withMediaType: .video).first?.segments
            .first(where: { !$0.isEmpty })?.timeMapping.target.start, time < first else { return nil }
        return try? generator.copyCGImage(at: first, actualTime: nil)
    }

    /// `0:07`, or `0:07.42` where a moment in a clip has to be exact.
    static func timestamp(_ seconds: Double, exact: Bool = false) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let hundredths = Int((seconds * 100).rounded())
        let whole = exact ? hundredths / 100 : Int(seconds.rounded())
        let (hours, minutes, rest) = (whole / 3600, whole / 60 % 60, whole % 60)
        let clock = hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
        return exact ? clock + String(format: ".%02d", hundredths % 100) : clock
    }

    static func detail(_ document: PDFDocument) -> String {
        document.pageCount == 1 ? "PDF" : "PDF · \(document.pageCount) pages"
    }

    /// What the still doesn't say: how long a clip runs, how many pages follow the first.
    static func detail(_ file: URL) -> String? {
        switch Kind(file) {
        case .video, .audio: return player(file).map { timestamp($0.duration.seconds) }
        case .pdf:
            return document(file).map(detail)
        case .page: return "Web page"
        case .other:
            guard let (handle, size) = open(file, maxBytes: .max) else { return nil }
            try? handle.close()
            return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        case .image, .vector: return nil
        }
    }
}
