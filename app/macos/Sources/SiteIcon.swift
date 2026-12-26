import AppKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Site icons for the live browser. Fetched without cookies or credentials (an ephemeral
/// session with storage disabled, never any profile's website data), decoded off the main
/// thread, cached for the process, and replaced by a neutral fallback when unavailable.
///
/// Many sites (gemini.google.com, chatgpt.com) 404 on `/favicon.ico` and declare their icon
/// only in `<link rel="icon">`, so the home page's link tags are tried first and
/// `/favicon.ico` is the last resort.
@MainActor
final class SiteIcons: ObservableObject {
    static let shared = SiteIcons()
    nonisolated static let maxImageBytes = 1_048_576
    nonisolated static let maxDecodedPixelSize = 64
    private static let maxCachedOrigins = 256
    private static let transportRetryDelay: TimeInterval = 60

    @Published private(set) var images: [String: NSImage] = [:]
    /// Origins whose icon is dark enough to vanish on a dark background (GitHub's black Octocat).
    @Published private(set) var darkIcons = Set<String>()
    private var order: [String] = []
    private var settled = Set<String>()
    private var inFlight = Set<String>()
    private var retryAfter: [String: Date] = [:]
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config)
    }()

    /// Origin key (`scheme://host[:port]`) for an `http` or `https` URL, with default ports removed.
    nonisolated static func cacheKey(for urlString: String) -> String? {
        originComponents(for: urlString)?.url?.absoluteString
    }

    /// `/favicon.ico` URL on the site's origin, for `http` and `https` URLs only.
    nonisolated static func faviconURL(for urlString: String) -> URL? {
        guard var components = originComponents(for: urlString) else { return nil }
        components.path = "/favicon.ico"
        return components.url
    }

    /// Single uppercase letter/digit from a web site's host (ignoring `www.`), or `nil` for non-web/blank URLs.
    nonisolated static func fallbackLetter(for urlString: String) -> String? {
        guard originComponents(for: urlString) != nil,
              let host = URL(string: urlString)?.host?.lowercased(),
              let first = (host.hasPrefix("www.") ? host.dropFirst(4) : host[...]).first, first.isLetter || first.isNumber else { return nil }
        return String(first).uppercased()
    }

    /// Decodes a raster favicon off the main thread, rejecting PDFs/non-images and capping pixels.
    nonisolated static func decodeImage(from data: Data) -> NSImage? {
        guard !data.isEmpty, data.count <= maxImageBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let typeID = CGImageSourceGetType(source) as String?,
              let utType = UTType(typeID),
              utType.conforms(to: .image),
              !utType.conforms(to: .pdf) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDecodedPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              cgImage.width > 0, cgImage.height > 0 else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    /// Whether an icon's visible pixels are dark enough to need a light backing in dark mode:
    /// alpha-weighted mean luminance below `threshold`, ignoring nearly transparent pixels.
    /// A fully opaque dark square is not flagged (its own edge stays visible), only icons whose
    /// shape is carried by dark ink on transparency.
    nonisolated static func isDarkIcon(_ image: CGImage, threshold: Double = 0.22) -> Bool {
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return false }
        var luminance = 0.0, weight = 0.0, transparent = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[index + 3]) / 255
            if alpha < 0.1 { transparent += 1; continue }
            // Premultiplied: un-premultiply before weighting by alpha again.
            let red = Double(pixels[index]) / 255 / alpha
            let green = Double(pixels[index + 1]) / 255 / alpha
            let blue = Double(pixels[index + 2]) / 255 / alpha
            luminance += (0.2126 * red + 0.7152 * green + 0.0722 * blue) * alpha
            weight += alpha
        }
        // An opaque tile shows its own outline; only transparent-backed ink disappears.
        guard weight > 0, transparent >= side * side / 8 else { return false }
        return luminance / weight < threshold
    }

    /// Pure lookup: whether the cached icon for this URL needs a light platter on dark backgrounds.
    func needsLightBacking(forURL urlString: String) -> Bool {
        guard let key = Self.cacheKey(for: urlString) else { return false }
        return darkIcons.contains(key)
    }

    private nonisolated static func originComponents(for urlString: String) -> URLComponents? {
        guard var components = URLComponents(string: urlString),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.percentEncodedHost?.lowercased(),
              !host.isEmpty else { return nil }
        components.scheme = scheme
        components.percentEncodedHost = host
        if (scheme == "http" && components.port == 80) || (scheme == "https" && components.port == 443) {
            components.port = nil
        }
        components.user = nil
        components.password = nil
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components
    }

    /// Pure cache lookup safe to call inside `View.body`.
    func cachedImage(forURL urlString: String) -> NSImage? {
        guard let key = Self.cacheKey(for: urlString) else { return nil }
        return images[key]
    }

    /// Triggers an ephemeral fetch if this origin isn't cached, settled, or backing off from a transport error.
    func loadIfNeeded(forURL urlString: String) {
        guard let key = Self.cacheKey(for: urlString),
              !settled.contains(key),
              !inFlight.contains(key),
              let faviconURL = Self.faviconURL(for: urlString) else { return }
        if let retry = retryAfter[key], Date() < retry { return }
        retryAfter.removeValue(forKey: key)
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        inFlight.insert(key)
        let session = session
        Task { [weak self] in
            let (decoded, isTransientError) = await Self.fetchIcon(favicon: faviconURL, session: session)
            guard let self else { return }
            self.inFlight.remove(key)
            if let decoded {
                self.store(decoded, for: key)
                self.settled.insert(key)
            } else if isTransientError {
                self.retryAfter[key] = Date().addingTimeInterval(Self.transportRetryDelay)
            } else {
                self.settled.insert(key)
            }
        }
    }

    /// Tries the home page's declared icons (at most five), then `/favicon.ico`. Transient only
    /// when nothing decoded and some request hit a transport error or a 5xx.
    private nonisolated static func fetchIcon(
        favicon: URL, session: URLSession
    ) async -> (image: NSImage?, transient: Bool) {
        var transient = false
        func get(_ url: URL) async -> (Data, URL)? {
            guard let (data, response) = try? await session.data(from: url) else {
                transient = true
                return nil
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status >= 500 { transient = true }
            guard (200..<300).contains(status) else { return nil }
            return (data, response.url ?? url)
        }
        var candidates: [URL] = []
        if let home = URL(string: "/", relativeTo: favicon)?.absoluteURL,
           let (data, finalURL) = await get(home) {
            let head = data.prefix(512 * 1024)
            if let html = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) {
                candidates = Array(iconURLs(in: html, base: finalURL).prefix(5))
            }
        }
        if !candidates.contains(favicon) { candidates.append(favicon) }
        for url in candidates {
            if let (data, _) = await get(url), let image = decodeImage(from: data) {
                return (image, false)
            }
        }
        return (nil, transient)
    }

    /// Icon URLs declared by `<link rel="…icon…">` tags, best first: sized raster icons
    /// nearest 32px (but not below 16px), then unsized ones, apple-touch icons, and SVG last.
    /// `mask-icon` and `fluid-icon` are skipped (monochrome or not favicons), as are non-https
    /// and `data:` URLs.
    nonisolated static func iconURLs(in html: String, base: URL) -> [URL] {
        struct Candidate { let url: URL; let rank: Int; let order: Int }
        let range = NSRange(html.startIndex..., in: html)
        guard let linkTag = try? NSRegularExpression(pattern: "<link\\b[^>]*>", options: .caseInsensitive)
        else { return [] }
        var found: [Candidate] = []
        for (order, match) in linkTag.matches(in: html, range: range).enumerated() {
            guard let tagRange = Range(match.range, in: html) else { continue }
            let tag = String(html[tagRange])
            guard let rel = attribute("rel", in: tag)?.lowercased(),
                  let href = attribute("href", in: tag), !href.isEmpty,
                  let url = URL(string: href.replacingOccurrences(of: "&amp;", with: "&"), relativeTo: base)?
                    .absoluteURL,
                  url.scheme == "https" else { continue }
            let rels = Set(rel.split(separator: " ").map(String.init))
            let isTouch = rels.contains("apple-touch-icon") || rels.contains("apple-touch-icon-precomposed")
            guard rels.contains("icon") || isTouch else { continue }
            let type = attribute("type", in: tag)?.lowercased() ?? ""
            let isSVG = type.contains("svg") || url.path.lowercased().hasSuffix(".svg")
            let size = attribute("sizes", in: tag)
                .flatMap { $0.lowercased().split(separator: "x").first.flatMap { Int($0) } }
            let rank: Int
            if isSVG { rank = 3000 }
            else if isTouch { rank = 2000 }
            else if let size { rank = size < 16 ? 1500 : abs(size - 32) }
            else { rank = 1000 }
            found.append(Candidate(url: url, rank: rank, order: order))
        }
        var seen = Set<URL>()
        return found.sorted { ($0.rank, $0.order) < ($1.rank, $1.order) }
            .map(\.url)
            .filter { seen.insert($0).inserted }
    }

    private nonisolated static func attribute(_ name: String, in tag: String) -> String? {
        // Not `\b`: that would also match `data-href=`.
        let pattern = "(?<![\\w-])\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag))
        else { return nil }
        for group in 1...3 {
            if let range = Range(match.range(at: group), in: tag) { return String(tag[range]) }
        }
        return nil
    }

    private func store(_ image: NSImage, for key: String) {
        if images[key] == nil {
            order.append(key)
            if order.count > Self.maxCachedOrigins {
                let evicted = order.removeFirst()
                images.removeValue(forKey: evicted)
                darkIcons.remove(evicted)
                settled.remove(evicted)
            }
        }
        images[key] = image
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
           Self.isDarkIcon(cgImage) {
            darkIcons.insert(key)
        } else {
            darkIcons.remove(key)
        }
    }
}

/// Gives dark, transparent-backed favicons a light rounded backing in dark mode so they stay
/// legible on the dark sidebar, the way Safari does. Other icons just take the frame.
private struct FaviconPlatter: ViewModifier {
    let isDark: Bool
    let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if isDark && colorScheme == .dark {
            content
                .frame(width: size - 4, height: size - 4)
                .frame(width: size, height: size)
                .background(Color.white.opacity(0.88), in: RoundedRectangle(cornerRadius: 3))
        } else {
            content.frame(width: size, height: size)
        }
    }
}

extension View {
    fileprivate func faviconPlatter(_ isDark: Bool, size: CGFloat) -> some View {
        modifier(FaviconPlatter(isDark: isDark, size: size))
    }
}

/// A site's icon, falling back to its initial or a globe.
@MainActor
struct SiteIcon: View {
    let url: String
    @ObservedObject private var icons = SiteIcons.shared

    var body: some View {
        iconContent
        .frame(width: 18, height: 18)
        .task(id: url) {
            icons.loadIfNeeded(forURL: url)
        }
    }

    @ViewBuilder
    private var iconContent: some View {
        if let image = icons.cachedImage(forURL: url) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .faviconPlatter(icons.needsLightBacking(forURL: url), size: 16)
                .clipShape(RoundedRectangle(cornerRadius: 3))
        } else if let letter = SiteIcons.fallbackLetter(for: url) {
            // Clip only the backing shape: an even-odd clipShape on Text drops glyphs on macOS.
            let tile = RoundedRectangle(cornerRadius: 4)
                .fill(Color.primary.opacity(0.08))
            ZStack {
                tile
                Text(letter)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 16, height: 16)
        } else {
            Image(systemName: "globe")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
        }
    }
}
