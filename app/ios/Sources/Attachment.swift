import ImageIO
import UIKit
import UniformTypeIdentifiers

/// A picture or file to go with a message, held here until it is sent.
struct Attachment: Identifiable, Equatable {
    /// `pcode.prompt_images.MAX_PROMPT_IMAGES`.
    static let most = 10
    /// `pcode.images.MAX_IMAGE_BYTES`, the most the strictest provider takes.
    private static let maxImageBytes = 5 * 1024 * 1024 * 3 / 4
    /// The longest side of a picture made smaller, `pcode.prompt_images.PASTE_SIDE`.
    private static let side = 2000
    private static let thumbnailSide = 180

    struct Problem: Error, Equatable {
        let text: String
    }

    let id = UUID()
    let name: String
    let data: Data
    /// Nil for what is not a picture.
    let thumbnail: UIImage?

    static func == (left: Self, right: Self) -> Bool { left.id == right.id }

    /// `data` made ready to send. A picture becomes one that every model takes: a screenshot
    /// is sent as it is, and a photo smaller, without where it was taken.
    init(name: String, data: Data, limit: Int) throws(Problem) {
        guard !data.isEmpty else { throw Problem(text: "\(name) is empty.") }
        var data = data, name = name
        var thumbnail: UIImage?
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }), type.conforms(to: .image),
           let small = Self.scaled(source, to: Self.thumbnailSide) {
            thumbnail = UIImage(cgImage: small)
            if !Self.isSendable(source, type: type, bytes: data.count) {
                guard let picture = Self.scaled(source, to: Self.side),
                      let jpeg = UIImage(cgImage: picture).jpegData(compressionQuality: 0.85)
                else { throw Problem(text: "\(name) could not be read.") }
                data = jpeg
                name = (name as NSString).deletingPathExtension + ".jpg"
            }
        }
        guard data.count <= limit else {
            throw Problem(text: "\(name) is too large. The limit is \(limit / 1_000_000) MB per file.")
        }
        (self.name, self.data, self.thumbnail) = (name, data, thumbnail)
    }

    private static func isSendable(_ source: CGImageSource, type: UTType, bytes: Int) -> Bool {
        let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let sides = [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight].compactMap { size?[$0] as? Int }
        return [.png, .gif, .webP].contains(type) && bytes <= maxImageBytes
            && sides.count == 2 && sides.allSatisfy { $0 <= 8000 }
    }

    private static func scaled(_ source: CGImageSource, to side: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
        ] as CFDictionary)
    }
}

/// A message as it was sent: its text, and the files `pcode.mobile_uploads` and pastes in
/// Pcode.app name in it by path.
struct SentMessage: Equatable {
    struct File: Identifiable, Equatable {
        let id: Int
        let name: String
        let isImage: Bool
        var media: MediaFile?
    }

    private(set) var text: String
    private(set) var files: [File] = []

    init(_ sent: String, media: [MediaFile]? = nil) {
        text = sent
        // Searching is not free, and few messages have any.
        guard sent.contains("/pcode/pastes/") else { return }
        // A whole path, in quotes when it has spaces.
        let path = /"[~\/][^"\n]*\/pcode\/pastes\/(?<quoted>[^"\/\n]+)"|[~\/][^\s"]*\/pcode\/pastes\/(?<bare>(?:paste-[0-9a-f]{12}\.png|file-[0-9a-f]{12}-[\w.\-]+))/
        let images = sent.matches(of: path).filter { !($0.quoted ?? $0.bare ?? "").hasPrefix("file-") }
        let pictures = Set(images.compactMap { $0.quoted ?? $0.bare })
        // Only drop adjacent references. In “A should look like B” both matter.
        let together = zip(images, images.dropFirst()).allSatisfy { first, next in
            sent[first.range.upperBound..<next.range.lowerBound].allSatisfy(\.isWhitespace)
        }
        let omitImages: Bool
        if together, let first = images.first, let last = images.last {
            let before = sent[..<first.range.lowerBound], after = sent[last.range.upperBound...]
            omitImages = (before.allSatisfy(\.isWhitespace) && after.first?.isWhitespace == true)
                || (after.allSatisfy(\.isWhitespace) && before.last?.isWhitespace == true)
        } else {
            omitImages = false
        }
        var numbers: [Substring: Int] = [:]
        var lines: [String] = []
        for line in sent.components(separatedBy: "\n") {
            var hasFiles = false
            let rest = line.replacing(path) { match in
                let kept = match.quoted ?? match.bare ?? ""
                hasFiles = true
                guard kept.hasPrefix("file-") else {
                    let number = numbers[kept] ?? numbers.count + 1
                    let name = pictures.count == 1 ? "Image" : "Image \(number)"
                    if numbers[kept] == nil {
                        numbers[kept] = number
                        let path = match.0.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                        let picture = media?.first { $0.path == path }
                        files.append(File(id: files.count, name: name, isImage: true, media: picture))
                    }
                    return omitImages ? "" : name
                }
                // Without `file-`, 12 digits and `-`.
                let name = String(kept.dropFirst(18))
                files.append(File(id: files.count, name: name, isImage: false))
                return name
            }
            // Below the text they are shown anyway, so a line of nothing else goes.
            if hasFiles, line.replacing(path, with: "").allSatisfy(\.isWhitespace) { continue }
            lines.append(rest)
        }
        text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `text` naming `files`, each on a line of its own below it.
    static func compose(_ text: String, files: [String]) -> String {
        let names = files.joined(separator: "\n")
        return text.allSatisfy(\.isWhitespace) ? names : "\(text)\n\n\(names)"
    }
}
