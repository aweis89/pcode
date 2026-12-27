import AppKit
import CryptoKit
import Foundation

/// A pasted or dropped image for the native composer, saved and named in the
/// prompt as pcode's `/paste-image` does (`src/pcode/prompt_images.py`,
/// `PcodeApp._paste_image` in `src/pcode/app.py`). The prompt stays text: the
/// host attaches any image file a prompt names, so only the path is inserted.
///
/// Pasted data is saved as `paste-<first 12 hex of its PNG's sha256>.png` in
/// `$XDG_STATE_HOME/pcode/pastes` (default `~/.local/state`), mode 0600, and
/// pastes older than 30 days are pruned on the way. One too large to send is
/// shrunk to `pasteSide` on its longest side, as pcode does with `sips`.
enum PastedImage {
    /// How long a pasted image is kept for a prompt (or a resend) to name it.
    static let pasteDays = 30
    /// The longest side an image too large to send is shrunk to.
    static let pasteSide = 2000
    /// `pcode.images.MAX_IMAGE_BYTES`: 5 MiB once base64-encoded.
    static let maxImageBytes = 5 * 1024 * 1024 * 3 / 4
    /// `pcode.images.MAX_IMAGE_SIDE`.
    static let maxImageSide = 8000

    struct Pasted: Equatable, Sendable {
        /// What to insert at the caret (see `insertion(_:before:)`).
        let reference: String
        /// The saved file, nil when the pasteboard named an existing file.
        let savedPath: URL?
        /// Why the image cannot be sent, if so; pcode warns and inserts nothing then.
        let unsendable: String?

        /// False for a dropped file the prompt only names (`pcode.images.IMAGE_SUFFIXES`).
        var isImage: Bool {
            let path = reference.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).lowercased()
            return [".png", ".jpg", ".jpeg", ".gif", ".webp"].contains { path.hasSuffix($0) }
        }
    }

    static var pastesDirectory: URL {
        let state = ProcessInfo.processInfo.environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            .map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state")
        return state.appendingPathComponent("pcode/pastes")
    }

    /// True if the pasteboard holds something `paste(from:)` would use.
    static func canPaste(_ pasteboard: NSPasteboard) -> Bool {
        !fileURLs(pasteboard).isEmpty || pasteboard.availableType(from: [.png, .tiff]) != nil
    }

    /// Whether ⌘V should take `paste(from:)` rather than the text view's own
    /// paste. Text wins whenever there is any: copying from a browser or a
    /// document often puts a picture of the selection beside its text, and the
    /// user meant the text. Only a pasteboard with no `.string` goes this way.
    static func prefersImage(_ pasteboard: NSPasteboard) -> Bool {
        (pasteboard.availableType(from: [.string]) == nil || transientPath(in: pasteboard) != nil) && canPaste(pasteboard)
    }

    /// The references for `pasteboard`: its file URLs as they are (as a terminal
    /// types a dropped file's path), else its image saved as a PNG. Empty when
    /// it holds neither. A file in a macOS temporary-items location (see
    /// `isTransient(_:)`) is saved as a paste instead, since it will not last.
    ///
    /// Off main only: converting, hashing and shrinking a Retina screenshot
    /// takes a noticeable moment. Read the pasteboard on main and use
    /// `paste(from:completion:)`, which does the rest on a background queue.
    static func paste(from pasteboard: NSPasteboard, directory: URL = pastesDirectory) -> [Pasted] {
        let urls = fileURLs(pasteboard)
        if !urls.isEmpty {
            return resolve(readTransient(urls), directory: directory)
        }
        guard let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff),
              let pasted = save(data, directory: directory) else { return [] }
        return [pasted]
    }

    /// `paste(from:)` for the main thread: the pasteboard is read here, saving
    /// happens on a background queue, and `completion` runs on main.
    static func paste(
        from pasteboard: NSPasteboard, directory: URL = pastesDirectory,
        completion: @escaping @Sendable ([Pasted]) -> Void
    ) {
        let urls = fileURLs(pasteboard)
        if !urls.isEmpty {
            // Read now: a transient file can vanish right after the drop.
            let files = readTransient(urls)
            guard files.contains(where: { $0.data != nil }) else {
                completion(resolve(files, directory: directory))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let pasted = resolve(files, directory: directory)
                DispatchQueue.main.async { completion(pasted) }
            }
            return
        }
        guard let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) else {
            completion([])
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let pasted = save(data, directory: directory).map { [$0] } ?? []
            DispatchQueue.main.async { completion(pasted) }
        }
    }

    /// Run macOS's interactive `screencapture` (drag a region, or Space for a
    /// window) and save the shot as a paste. `completion` runs on main with nil
    /// when the user cancelled or nothing was captured. Needs Screen Recording
    /// permission for anything beyond the desktop and this app's own windows;
    /// macOS asks on first use.
    static func takeScreenshot(
        directory: URL = pastesDirectory, completion: @escaping @Sendable (Pasted?) -> Void
    ) {
        let shot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-screenshot-\(UUID().uuidString).png")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        // -i interactive, -x no shutter sound, -t png.
        process.arguments = ["-i", "-x", "-t", "png", shot.path]
        process.terminationHandler = { _ in
            let pasted = (try? Data(contentsOf: shot)).flatMap { save($0, directory: directory) }
            try? FileManager.default.removeItem(at: shot)
            DispatchQueue.main.async { completion(pasted) }
        }
        do {
            try process.run()
        } catch {
            DispatchQueue.main.async { completion(nil) }
        }
    }

    private static func fileURLs(_ pasteboard: NSPasteboard) -> [URL] {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        return urls.isEmpty ? transientPath(in: pasteboard).map { [$0] } ?? [] : urls
    }

    /// The screenshot named by a pasteboard that holds only its path as text, as some apps and
    /// terminals pass one on. As text it would be a dead path by the time the agent looks. Nil
    /// when it can't be read here: then the text is all there is.
    private static func transientPath(in pasteboard: NSPasteboard) -> URL? {
        guard let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.hasPrefix("/"), !text.contains("\n") else { return nil }
        let url = URL(fileURLWithPath: text)
        guard isTransient(url), transientImageExtensions.contains(url.pathExtension.lowercased()),
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return url
    }

    /// A file macOS deletes soon after handing it over: the screenshot
    /// thumbnail's file promise lands in `.../TemporaryItems/NSIRD_screencaptureui_*/`
    /// and is removed once the thumbnail saves or is reaped. It also carries a
    /// `com.apple.macl` xattr, so the pcode host may not be allowed to read it.
    static func isTransient(_ url: URL) -> Bool {
        url.isFileURL && url.path.contains("/TemporaryItems/NSIRD_")
    }

    /// Image types a transient file is read for; a screen recording shares the
    /// thumbnail's folder and is left as its path.
    static let transientImageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "tiff", "tif", "heic"]
    /// Larger than any screenshot (a 6K Retina PNG is ~30 MB), so reading on main stays quick.
    static let maxTransientBytes = 64 * 1024 * 1024

    /// `urls` with the bytes of each transient image, read in this process (a
    /// plain read, so no xattr comes along). Images only, and capped, so this
    /// stays cheap enough for main.
    private static func readTransient(_ urls: [URL]) -> [(url: URL, data: Data?)] {
        urls.map { url in
            guard isTransient(url),
                  transientImageExtensions.contains(url.pathExtension.lowercased()),
                  let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                  size <= maxTransientBytes
            else { return (url, nil) }
            return (url, try? Data(contentsOf: url))
        }
    }

    /// A reference per file: transient bytes saved as a paste, anything else
    /// (or a transient file that could not be read or saved) as its own path.
    /// Off main only when any bytes were read (see `paste(from:)`).
    private static func resolve(_ files: [(url: URL, data: Data?)], directory: URL) -> [Pasted] {
        files.map { file in
            file.data.flatMap { save($0, directory: directory) }
                ?? Pasted(reference: reference(file.url), savedPath: nil, unsendable: nil)
        }
    }

    /// `prompt_images.paste`: save image data (PNG, or anything `NSBitmapImageRep`
    /// reads, converted to PNG), shrinking it if it is too large to send.
    /// Off main only (see `paste(from:)`).
    static func save(_ data: Data, directory: URL = pastesDirectory, now: Date = Date()) -> Pasted? {
        guard let png = pngData(data) else { return nil }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }
        prune(directory, now: now)
        let hash = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined().prefix(12)
        let path = directory.appendingPathComponent("paste-\(hash).png")
        guard write(png, to: path) else { return nil }
        var why = unsendable(png)
        if why != nil, let shrunk = downscaled(png, side: pasteSide), write(shrunk, to: path) {
            why = unsendable(shrunk)
        }
        return Pasted(reference: reference(path), savedPath: path, unsendable: why)
    }

    /// `prompt_images.reference`: the path with `~` for home, quoted when it holds whitespace.
    static func reference(_ path: URL, home: String = NSHomeDirectory()) -> String {
        var text = path.path
        if text.hasPrefix(home + "/") { text = "~" + text.dropFirst(home.count) }
        return text.contains(where: \.isWhitespace) ? "\"\(text)\"" : text
    }

    /// What to insert at the caret, as pcode inserts a paste: a space first
    /// unless the text before the caret is empty or ends in whitespace, and one after.
    static func insertion(_ reference: String, before: String) -> String {
        let space = before.isEmpty || before.last!.isWhitespace ? "" : " "
        return "\(space)\(reference) "
    }

    /// `pcode.images.unsendable`: why no provider would take the image, or nil.
    static func unsendable(_ data: Data) -> String? {
        if data.count > maxImageBytes {
            return "\(data.count) bytes, and the limit is \(maxImageBytes)"
        }
        if let rep = NSBitmapImageRep(data: data), max(rep.pixelsWide, rep.pixelsHigh) > maxImageSide {
            return "\(rep.pixelsWide)x\(rep.pixelsHigh) pixels, and the limit is \(maxImageSide) on a side"
        }
        return nil
    }

    /// `data` as PNG; PNG data is kept byte for byte.
    static func pngData(_ data: Data) -> Data? {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return data }
        return NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
    }

    /// `sips --resampleHeightWidthMax side`: the PNG scaled so its longest side
    /// is `side` pixels, or nil when it is already within it.
    static func downscaled(_ png: Data, side: Int) -> Data? {
        guard let rep = NSBitmapImageRep(data: png) else { return nil }
        let width = rep.pixelsWide, height = rep.pixelsHigh
        let longest = max(width, height)
        guard longest > side, let image = rep.cgImage else { return nil }
        let scale = Double(side) / Double(longest)
        let newWidth = max(1, Int((Double(width) * scale).rounded()))
        let newHeight = max(1, Int((Double(height) * scale).rounded()))
        guard let context = CGContext(
            data: nil, width: newWidth, height: newHeight, bitsPerComponent: 8, bytesPerRow: 0,
            space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) ?? CGContext(
            data: nil, width: newWidth, height: newHeight, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        guard let scaled = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: scaled).representation(using: .png, properties: [:])
    }

    /// Remove `paste-*.png` files older than `pasteDays`.
    private static func prune(_ directory: URL, now: Date) {
        let manager = FileManager.default
        let cutoff = now.addingTimeInterval(-Double(pasteDays) * 24 * 60 * 60)
        for name in (try? manager.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasPrefix("paste-") && name.hasSuffix(".png") {
            let url = directory.appendingPathComponent(name)
            if let modified = (try? manager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date, modified < cutoff {
                try? manager.removeItem(at: url)
            }
        }
    }

    /// Write with mode 0600 (a screenshot can hold anything that was on
    /// screen) through a `.tmp` sibling and a rename, so a prompt already
    /// naming the file never reads it half written.
    private static func write(_ data: Data, to path: URL) -> Bool {
        let temporary = path.deletingPathExtension().appendingPathExtension("\(getpid()).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary.path, path.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            return true
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
    }
}
