import AppKit
import ImageIO

/// Turns frames into images off the main thread, skipping to the newest when it falls behind.
final class LiveBrowserFrameDecoder: @unchecked Sendable {
    /// Called on the main thread, in order.
    @MainActor var onFrame: ((CGImage) -> Void)?
    private let queue = DispatchQueue(label: "pcode.live-browser.decode", qos: .userInteractive)
    private let lock = NSLock()
    private var newest: (data: String, page: String)?
    private var current: String?

    /// The page on screen; frames still arriving from another are dropped.
    var page: String? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue; newest = nil } }
    }

    func decode(_ data: String, from page: String) {
        let idle = lock.withLock {
            let idle = newest == nil
            newest = (data, page)
            return idle
        }
        guard idle else { return }  // The decode already queued will pick this one up.
        queue.async { [self] in
            guard let frame = lock.withLock({ () -> (data: String, page: String)? in
                defer { newest = nil }
                return newest
            }), let image = Self.image(frame.data) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { if self.page == frame.page { self.onFrame?(image) } }
            }
        }
    }

    static func image(_ base64: String) -> CGImage? {
        guard let data = Data(base64Encoded: base64),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        // Decode here: a lazy image would decode on the main thread, when it is first drawn.
        return CGImageSourceCreateImageAtIndex(
            source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

/// How the surface feels, in numbers: frames in the last second, and the wait from an input
/// to the next frame shown. On a page that moves by itself that frame may not be the input's.
struct LiveBrowserMeter {
    private var frames: [CFTimeInterval] = []
    private var waits: [Double] = []
    private var pending: CFTimeInterval?
    private var reported: CFTimeInterval = 0

    mutating func input(at now: CFTimeInterval = CACurrentMediaTime()) { if pending == nil { pending = now } }

    /// True when `summary` is due a refresh.
    mutating func frame(at now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        frames.append(now)
        frames.removeAll { now - $0 > 1 }
        if let start = pending {
            waits.append((now - start) * 1000)
            waits = waits.suffix(60)
            pending = nil
        }
        guard now - reported > 0.25 else { return false }
        reported = now
        return true
    }

    var recent: [Int] { waits.map { Int($0) } }

    var summary: String {
        guard !waits.isEmpty else { return "\(frames.count) fps" }
        let sorted = waits.sorted()
        let slow = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        return String(format: "%d fps · input %.0f ms · p95 %.0f ms", frames.count, sorted[sorted.count / 2], slow)
    }
}
