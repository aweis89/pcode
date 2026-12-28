import Foundation

/// How a file is shown, by its extension; reading it can still find it is no such thing.
enum MediaKind {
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
