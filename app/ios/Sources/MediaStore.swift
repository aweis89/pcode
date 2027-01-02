import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import Observation
import UIKit
import UniformTypeIdentifiers

/// The files on the Mac that the open session's answers show. Each is fetched once, piece by
/// piece, and kept on the phone.
@MainActor @Observable
final class MediaStore {
    enum State: Equatable {
        case waiting
        /// How much of it is here, from 0 to 1.
        case loading(Double)
        case ready(URL)
        case failed(String)
    }

    enum Piece {
        case data(Data, total: Int)
        /// Why there is none, and what the file is now if it changed.
        case refused(String, now: MediaFile? = nil)
    }

    /// Larger pictures and movies wait for a tap.
    static let largestUnasked = 5_000_000

    static func previewsVideo(_ file: MediaFile) -> Bool {
        guard file.kind == .video, file.missing == nil, let bytes = file.bytes else { return false }
        return (1...largestUnasked).contains(bytes)
    }

    nonisolated static let stopped = "This stopped loading."

    /// Asks the Mac for the piece that starts at an offset.
    @ObservationIgnored var fetch: (MediaFile, Int) async -> Piece = { _, _ in .refused(stopped) }
    /// Asks the Mac for a picture of a video.
    @ObservationIgnored var fetchPoster: (MediaFile) async -> Data? = { _ in nil }
    /// Which computer the files are on.
    @ObservationIgnored var machine = ""

    /// What is known of one file. Each is observed by itself: with all of them in one, every picture
    /// of the conversation was updated for each piece of any file that came.
    @Observable final class Entry {
        fileprivate(set) var state: State?
    }

    @ObservationIgnored private var entries: [String: Entry] = [:]
    @ObservationIgnored private var tidying: Task<Void, Never>?
    /// Videos the Mac has no picture of. Trying takes it seconds, while other files wait.
    @ObservationIgnored private var posterless: Set<String> = []
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let cache: MediaCache
    /// Whether a piece is on its way, and who asks next.
    @ObservationIgnored private var isAsking = false
    @ObservationIgnored private var line: [CheckedContinuation<Void, Never>] = []

    init(cache: MediaCache = MediaCache()) { self.cache = cache }

    func state(of file: MediaFile) -> State {
        entry(file.id).state ?? file.missing.map(State.failed) ?? .waiting
    }

    private func entry(_ id: String) -> Entry {
        if let known = entries[id] { return known }
        let new = Entry()
        entries[id] = new
        return new
    }

    /// Use the copy from an earlier look, if it is still here.
    func recall(_ file: MediaFile) {
        if case .ready(let place) = entry(file.id).state, !FileManager.default.fileExists(atPath: place.path) {
            entry(file.id).state = nil
        }
        guard entry(file.id).state == nil, let kept = cache.kept(file, on: machine) else { return }
        entry(file.id).state = .ready(kept)
    }

    func load(_ file: MediaFile, automatically: Bool = false) {
        recall(file)
        if case .ready = entry(file.id).state { return }
        guard tasks[file.id] == nil else { return }
        entry(file.id).state = .loading(0)
        tasks[file.id] = Task {
            let outcome = await download(file, automatically: automatically)
            // Stopped, and maybe asked for again since.
            guard !Task.isCancelled else { return }
            tasks[file.id] = nil
            entry(file.id).state = outcome
        }
    }

    /// Where a picture of the video `file` is, to show before the video itself is here.
    func poster(of file: MediaFile) async -> URL? {
        let machine = machine
        // Kept like the files themselves, under a name of its own.
        let picture = MediaFile(path: file.path + ".poster.jpg", stamp: file.stamp)
        if let kept = cache.kept(picture, on: machine) { return kept }
        guard !posterless.contains(file.id) else { return nil }
        var data: Data?
        _ = await inTurn {
            if !Task.isCancelled { data = await fetchPoster(file) }
            return .refused(Self.stopped)
        }
        if data == nil, !Task.isCancelled { posterless.insert(file.id) }
        guard let data, let partial = try? cache.partial() else { return nil }
        defer { try? FileManager.default.removeItem(at: partial) }
        guard (try? data.write(to: partial)) != nil else { return nil }
        tidy()
        return try? cache.keep(partial, as: picture, on: machine)
    }

    func stop(_ file: MediaFile) {
        tasks.removeValue(forKey: file.id)?.cancel()
        entry(file.id).state = nil
    }

    /// The session is no longer open, so nothing more of its files can come.
    func leave() {
        for task in tasks.values { task.cancel() }
        tasks = [:]
        // Views hold on to these, so they stay and start over.
        for entry in entries.values where entry.state != nil { entry.state = nil }
        posterless = []
    }

    private func download(_ asked: MediaFile, automatically: Bool) async -> State {
        let tooLarge = State.failed("This file grew beyond the preview limit.")
        var file = asked
        let machine = machine
        do {
            let partial = try cache.partial()
            defer { try? FileManager.default.removeItem(at: partial) }
            let handle = try FileHandle(forWritingTo: partial)
            defer { try? handle.close() }
            var offset = 0, hasRestarted = false
            while true {
                let piece = await inTurn { Task.isCancelled ? .refused(Self.stopped) : await fetch(file, offset) }
                if Task.isCancelled { return .waiting }
                switch piece {
                case .data(let data, let total):
                    if automatically && total > Self.largestUnasked { return tooLarge }
                    guard !data.isEmpty else { return .failed("Your Mac did not send all of this file.") }
                    try handle.write(contentsOf: data)
                    offset += data.count
                    if offset < total {
                        entry(asked.id).state = .loading(Double(offset) / Double(total))
                        continue
                    }
                    try handle.close()
                    if file.kind == .vector { try await draw(partial, sized: file) }
                    let place = try cache.keep(partial, as: file, on: machine)
                    tidy()
                    return .ready(place)
                case .refused(let reason, let now):
                    // It changed since the answer came, so start over with what it is now.
                    guard let now, now.stamp != nil, !hasRestarted else { return .failed(now?.missing ?? reason) }
                    file = now
                    hasRestarted = true
                    if let kept = cache.kept(file, on: machine) { return .ready(kept) }
                    if automatically && (file.bytes ?? Int.max) > Self.largestUnasked { return tooLarge }
                    try handle.truncate(atOffset: 0)
                    offset = 0
                }
            }
        } catch is CannotDraw {
            return .failed("This drawing can’t be shown.")
        } catch {
            return .failed("This device could not save the file.")
        }
    }

    /// Make room, off the main thread, as it looks at every file there is. Once for all that come
    /// together.
    private func tidy() {
        guard tidying == nil else { return }
        tidying = Task { [cache] in
            try? await Task.sleep(for: .seconds(2))
            await Task.detached(priority: .utility) { cache.prune() }.value
            tidying = nil
        }
    }

    /// Files take turns, a piece each: a video doesn't hold up the pictures, and there is
    /// never more than one piece ahead of a ping.
    private func inTurn(_ ask: () async -> Piece) async -> Piece {
        if isAsking { await withCheckedContinuation { line.append($0) } }
        isAsking = true
        defer {
            if line.isEmpty { isAsking = false } else { line.removeFirst().resume() }
        }
        return await ask()
    }

    private struct CannotDraw: Error {}

    /// As on the Mac. A larger one is a picture packed in an SVG, or a mistake.
    nonisolated private static let largestDrawing = 8 * 1024 * 1024

    /// Put a picture of an SVG in its place: nothing else on iOS can show one. Only WebKit's
    /// part is on the main thread.
    @concurrent nonisolated private func draw(_ svg: URL, sized file: MediaFile) async throws {
        let bytes = try svg.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes <= Self.largestDrawing else { throw CannotDraw() }
        let data = try Data(contentsOf: svg)
        let size = CGSize(width: file.width ?? 800, height: file.height ?? 600)
        let scale = 2000 / max(size.width, size.height)
        let pixels = CGSize(width: max(1, size.width * scale), height: max(1, size.height * scale))
        guard SVGWeight.isBearable(data), let drawn = await SVGRenderer.shared.draw(data, pixels: pixels),
              let context = CGContext(
                data: nil, width: drawn.width, height: drawn.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CannotDraw() }
        // On paper, as most are drawn for a white page. Judging by its ink goes wrong: pale boxes
        // with dark arrows count as light.
        let frame = CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(frame)
        context.draw(drawn, in: frame)
        guard let picture = context.makeImage(),
              let place = CGImageDestinationCreateWithURL(svg as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw CannotDraw() }
        CGImageDestinationAddImage(place, picture, nil)
        guard CGImageDestinationFinalize(place) else { throw CannotDraw() }
    }
}

/// Files that were fetched, in a folder iOS may empty when it needs the room.
struct MediaCache {
    var folder = URL.cachesDirectory.appending(path: "media", directoryHint: .isDirectory)
    /// The most it holds, in bytes. The ones not looked at for longest go first.
    var limit = 500_000_000

    /// Each file has a folder, so it keeps its name, which Quick Look shows.
    private func place(of file: MediaFile, on machine: String) -> URL {
        let key = SHA256.hash(data: Data("\(machine)\n\(file.stamp ?? "")\n\(file.path)".utf8))
        let name = String(file.name.suffix(120)).replacingOccurrences(of: "/", with: "-")
        return folder.appending(path: key.map { String(format: "%02x", $0) }.joined(), directoryHint: .isDirectory)
            .appending(path: file.kind == .vector ? name + ".png" : name, directoryHint: .notDirectory)
    }

    func kept(_ file: MediaFile, on machine: String) -> URL? {
        let place = place(of: file, on: machine)
        guard file.stamp != nil, FileManager.default.fileExists(atPath: place.path) else { return nil }
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: place.deletingLastPathComponent().path)
        return place
    }

    /// An empty file to write one into as it comes.
    func partial() throws -> URL {
        let place = URL.temporaryDirectory.appending(path: "media-\(UUID().uuidString)")
        try Data().write(to: place)
        return place
    }

    func keep(_ partial: URL, as file: MediaFile, on machine: String) throws -> URL {
        let place = place(of: file, on: machine), home = place.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: home)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: partial, to: place)
        return place
    }

    /// Remove the ones not looked at for longest, until the rest fit. Slow with many files.
    func prune() {
        let files = FileManager.default
        func used(_ home: URL) -> Date {
            (try? files.attributesOfItem(atPath: home.path))?[.modificationDate] as? Date ?? .distantPast
        }
        let homes = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var kept = homes.map { home in
            let inside = (try? files.contentsOfDirectory(at: home, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            let bytes = inside.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
            return (home: home, bytes: bytes, used: used(home))
        }.sorted { $0.used > $1.used }
        var total = kept.reduce(0) { $0 + $1.bytes }
        while total > limit, let oldest = kept.popLast() {
            // The newest stays, however large.
            guard !kept.isEmpty else { return }
            // Looked at again since.
            guard used(oldest.home) <= oldest.used else { continue }
            try? files.removeItem(at: oldest.home)
            total -= oldest.bytes
        }
    }
}

/// Pictures as large as they show, never decoded whole: a screenshot of a long page can be
/// hundreds of megabytes in memory.
enum Thumbnail {
    struct Picture: @unchecked Sendable {
        let image: CGImage
        /// `CGImage.inkLightness`
        let ink: CGFloat?
        var duration: String?
    }

    private final class Box {
        let picture: Picture
        init(_ picture: Picture) { self.picture = picture }
    }

    // NSCache is safe to use from any thread.
    nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()

    /// `maxPixels` is for its longer side.
    static func of(_ file: URL, maxPixels: Int) async -> Picture? {
        let key = "\(maxPixels) \(file.path)" as NSString
        if let known = cache.object(forKey: key) { return known.picture }
        let made: Picture?
        if MediaKind(file) == .video {
            made = await poster(file, maxPixels: maxPixels)
        } else {
            made = await Task.detached(priority: .userInitiated) { decode(file, maxPixels: maxPixels) }.value
        }
        if let made { cache.setObject(Box(made), forKey: key, cost: made.image.bytesPerRow * made.image.height) }
        return made
    }

    private static func poster(_ file: URL, maxPixels: Int) async -> Picture? {
        let asset = AVURLAsset(url: file)
        let seconds = (try? await asset.load(.duration).seconds) ?? 0
        guard !Task.isCancelled else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixels, height: maxPixels)
        // Skip a black opening frame without missing the start of a short recording.
        let offset = seconds.isFinite && seconds > 0 ? min(0.5, seconds / 10) : 0
        let time = CMTime(seconds: offset, preferredTimescale: 600)
        guard let frame = try? await generator.image(at: time) else { return nil }
        return Picture(image: frame.image, ink: nil, duration: duration(seconds))
    }

    static func duration(_ seconds: Double) -> String? {
        guard let whole = Int(exactly: seconds.rounded(.up)), whole > 0 else { return nil }
        return Duration.seconds(whole).formatted(.time(pattern: whole >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    static func decode(_ file: URL, maxPixels: Int) -> Picture? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels,
              ] as CFDictionary) else { return nil }
        return Picture(image: image, ink: image.inkLightness)
    }
}
