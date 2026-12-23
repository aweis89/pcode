import AppKit
import ImageIO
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

    /// Decode a bounded first frame off the UI thread. Don't feed a URL to ImageIO or
    /// wait on a pipe if a path in an answer doesn't actually name a regular image.
    static func thumbnail(_ file: URL) -> CGImage? {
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
              let data = try? handle.read(upToCount: Int(info.st_size)),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64_000_000 / height else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 1200,
        ] as CFDictionary)
    }
}

/// A fixed slot keeps following prose still while a thumbnail loads or fails. A reused
/// row drops its buttons, so a late decode can never paint a different answer.
final class PCodeMarkdownImageButton: NSButton {
    static let height: CGFloat = 288
    static let slotHeight = height + 6
    private static let decoder = DispatchQueue(label: "pcode.markdown-images", qos: .userInitiated)
    let file: URL

    init(file: URL) {
        self.file = file
        super.init(frame: .zero)
        isBordered = false
        imageScaling = .scaleProportionallyDown
        alignment = .left
        lineBreakMode = .byTruncatingMiddle
        title = file.lastPathComponent
        toolTip = file.path
        isEnabled = false
        target = self
        action = #selector(openImage)
        Self.decoder.async { [weak self] in
            guard self != nil else { return }
            let thumbnail = PCodeMarkdownImage.thumbnail(file)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let thumbnail {
                    self.image = NSImage(cgImage: thumbnail, size: .zero)
                    self.imagePosition = .imageOnly
                    self.setAccessibilityLabel("Enlarge \(file.lastPathComponent)")
                } else {
                    self.title = "Preview unavailable. Copy path: \(file.path)"
                    self.contentTintColor = .linkColor
                }
                self.isEnabled = true
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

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
    let file: URL

    func makeNSView(context: Context) -> PCodeMarkdownImageButton { PCodeMarkdownImageButton(file: file) }
    func updateNSView(_ view: PCodeMarkdownImageButton, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PCodeMarkdownImageButton, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: PCodeMarkdownImageButton.height)
    }
}
