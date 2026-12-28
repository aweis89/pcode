import Accelerate
import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// Something the agent did, drawn on the recording: its input moves no pointer, so without
/// this the app would seem to change by itself.
enum GUIRecordingMark: Equatable {
    /// At a point in agent pixels (`VirtualDisplayGeometry.agentSize`, top-left origin).
    case click(CGPoint)
    case scroll(CGPoint)
    /// Keys or typed text, shown as a caption.
    case caption(String)

    static func typed(_ text: String, submit: Bool) -> Self {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        let shown = line.count > 40 ? line.prefix(40) + "…" : line[...]
        return .caption("Type “\(shown)”" + (submit ? " ⏎" : ""))
    }

    static func pressed(_ key: String, modifiers: [String]) -> Self {
        let symbols = ["control": "⌃", "option": "⌥", "shift": "⇧", "cmd": "⌘"]
        let held = ["control", "option", "shift", "cmd"].filter(modifiers.contains).compactMap { symbols[$0] }.joined()
        let named = ["return": "⏎", "enter": "⏎", "tab": "⇥", "escape": "esc", "up": "↑", "down": "↓", "left": "←", "right": "→"]
        let name = named[key.lowercased()] ?? (key.count == 1 ? key.uppercased() : key)
        return .caption((modifiers.contains("fn") ? "fn " : "") + held + name)
    }
}

/// How much of the time that passes goes into the video. An agent thinks for many seconds
/// between actions; nobody wants to watch that, so a still stretch is cut short.
struct GUIRecordingClock {
    /// How long a still picture is kept after the last change or action.
    static let stillness: TimeInterval = 1.5

    private(set) var videoTime: TimeInterval = 0
    private var last: TimeInterval?
    private var lastActivity: TimeInterval = 0

    /// Move to wall time `now`. False while the picture has been still too long to keep.
    mutating func advance(to now: TimeInterval, active: Bool) -> Bool {
        let step = last.map { max(0, now - $0) } ?? 0
        if active || last == nil { lastActivity = now }
        last = now
        guard now - lastActivity <= Self.stillness else { return false }
        // A late timer must not turn into a jump in the video.
        videoTime += min(step, 0.25)
        return true
    }
}

/// A finished recording.
struct GUIRecording: Equatable {
    let file: URL
    let duration: TimeInterval
    /// Why it ended before the agent stopped it.
    let note: String?

    var length: String {
        let seconds = Int(duration.rounded())
        return "\(seconds / 60):" + String(format: "%02d", seconds % 60)
    }

    var message: String {
        "Saved a \(length) recording to \(file.path)." + (note.map { " \($0)" } ?? "")
    }

    /// `$XDG_STATE_HOME/pcode/recordings`, beside the pasted images and kept as long.
    static var directory: URL {
        PastedImage.pastesDirectory.deletingLastPathComponent().appendingPathComponent("recordings", isDirectory: true)
    }
    static let keepFor: TimeInterval = 30 * 24 * 60 * 60

    /// A fresh private file to record into, dropping recordings past their time.
    static func newFile(in directory: URL = directory, now: Date = Date()) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for old in (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where old.lastPathComponent.hasPrefix("gui-") && old.pathExtension == "mp4" {
            let modified = try? old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let modified, now.timeIntervalSince(modified) > keepFor { try? files.removeItem(at: old) }
        }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        return directory.appendingPathComponent("gui-\(stamp.string(from: now))-\(UUID().uuidString.prefix(6).lowercased()).mp4")
    }
}

/// Turns captured frames and marks into an H.264 file. Not thread-safe: `GUIRecorder` calls it
/// on one queue. Takes the time as an argument, so tests can run it without a screen.
final class GUIRecordingWriter {
    static let framesPerSecond = 15.0
    /// Enough to judge a motion by, which at 15 is over in four pictures. Asked for, as it is
    /// four times the work.
    static let smoothFramesPerSecond = 60.0
    private static let markLife: TimeInterval = 1.2
    /// In the agent's pixels.
    private static let captionStrip: CGFloat = 36

    let file: URL
    private var shot: GUIRecordingShot
    /// Pixels for one of the agent's, which the marks are sized in.
    private let unit: CGFloat
    /// The picture, with a strip for captions under it: there they never hide the app.
    let size: CGSize
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var clock = GUIRecordingClock()
    private var frame: CVPixelBuffer?
    /// The picture differs from the last one written.
    private var changed = false
    private var marks: [(mark: GUIRecordingMark, start: TimeInterval)] = []
    private var pendingMarks: [GUIRecordingMark] = []
    private var lastWritten: CMTime?

    var videoTime: TimeInterval { clock.videoTime }
    /// The file can't be written any more, such as on a full disk.
    var failed: Bool { writer.status == .failed }

    init(file: URL, shot: GUIRecordingShot) throws {
        self.file = file
        self.shot = shot
        unit = shot.display.width / VirtualDisplayGeometry.agentSize.width
        size = CGSize(width: shot.size.width, height: shot.size.height + GUIRecordingShot.even(Self.captionStrip * unit))
        writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        // Starts playing before it has fully loaded, wherever it gets attached.
        writer.shouldOptimizeForNetworkUse = true
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: Self.bitRate(for: size)],
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
        ])
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? VirtualDisplayError(description: "Could not start the video file.")
        }
        // Only this user may read what an app under test had on screen.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        writer.startSession(atSourceTime: .zero)
    }

    /// The most the encoder may spend on average. A screen mostly stands still and takes far
    /// less; the cap keeps five minutes of constant motion under 300 MB.
    static func bitRate(for size: CGSize) -> Int { min(8_000_000, max(2_000_000, Int(size.width * size.height * 2))) }

    /// Keep `windows` (points on the display) in the picture.
    func follow(_ windows: [CGRect]) {
        let before = shot
        shot.follow(windows)
        if shot != before { changed = true }
    }

    /// `buffer` is the whole display.
    func push(_ buffer: CVPixelBuffer) {
        frame = buffer
        changed = true
    }

    func mark(_ mark: GUIRecordingMark) { pendingMarks.append(mark) }

    /// Write the picture as it is at `now`, when it changed or a mark is moving on it.
    func tick(at now: TimeInterval) {
        // Nothing counts until there is a picture: the video starts with the first frame.
        guard frame != nil else { return }
        let active = changed || !marks.isEmpty || !pendingMarks.isEmpty
        guard clock.advance(to: now, active: active) else { return }
        for mark in pendingMarks {
            // One caption at a time; the newer one says what is happening now.
            if case .caption = mark { marks.removeAll { if case .caption = $0.mark { true } else { false } } }
            marks.append((mark, clock.videoTime))
        }
        pendingMarks.removeAll()
        // One more write after the last mark expires, to clear it.
        if !marks.isEmpty { changed = true }
        marks.removeAll { clock.videoTime - $0.start >= Self.markLife }
        if changed { write() }
    }

    private func write() {
        // A tick that finds the encoder busy tries again next time.
        guard input.isReadyForMoreMediaData, let frame, let pool = adaptor.pixelBufferPool else { return }
        var made: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let output = made else { return }
        draw(frame, into: output)
        // Two equal times fail the whole file, and ticks can land closer than one step.
        var time = Self.time(clock.videoTime)
        if let lastWritten { time = max(time, lastWritten + CMTime(value: 1, timescale: Self.timescale)) }
        if adaptor.append(output, withPresentationTime: time) {
            lastWritten = time
            changed = false
        }
    }

    private static let timescale: CMTimeScale = 600
    private static func time(_ seconds: TimeInterval) -> CMTime { CMTime(seconds: seconds, preferredTimescale: timescale) }

    /// Close the file and return its length, or nil (and no file) if nothing was captured.
    func finish() async -> TimeInterval? {
        guard let lastWritten, writer.status == .writing else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        // Holds the last picture to the end, long enough to see in the shortest clip. A frame
        // at the very end would be cut.
        let end = max(clock.videoTime, lastWritten.seconds + 1 / Self.framesPerSecond, 0.5)
        input.markAsFinished()
        writer.endSession(atSourceTime: Self.time(end))
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        return end
    }

    // MARK: Drawing

    private func draw(_ source: CVPixelBuffer, into output: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(output, [])
        defer {
            CVPixelBufferUnlockBaseAddress(output, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        guard let from = CVPixelBufferGetBaseAddress(source), let to = CVPixelBufferGetBaseAddress(output) else { return }
        let toRow = CVPixelBufferGetBytesPerRow(output)
        // Opaque black, wherever the picture doesn't reach.
        var black: UInt32 = 0xFF00_0000
        memset_pattern4(to, &black, toRow * CVPixelBufferGetHeight(output))
        copy(from, rowBytes: CVPixelBufferGetBytesPerRow(source),
             size: CGSize(width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source)), to: to, rowBytes: toRow)
        guard !marks.isEmpty, let context = CGContext(
            data: to, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: toRow,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        // Top-left origin, like the display's coordinates.
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        for (mark, start) in marks {
            draw(mark, progress: (clock.videoTime - start) / Self.markLife, in: context)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// The part of the display showing, pixel for pixel when it fits.
    private func copy(
        _ from: UnsafeMutableRawPointer, rowBytes fromRow: Int, size source: CGSize, to: UnsafeMutableRawPointer, rowBytes toRow: Int
    ) {
        let part = shot.crop.intersection(CGRect(origin: .zero, size: source))
        guard !part.isEmpty else { return }
        let first = from + Int(part.minY) * fromRow + Int(part.minX) * 4
        let corner = shot.place(part.origin), end = shot.place(CGPoint(x: part.maxX, y: part.maxY))
        let x = Int(corner.x.rounded()), y = Int(corner.y.rounded())
        let width = min(Int(end.x.rounded()), Int(shot.size.width)) - x, height = min(Int(end.y.rounded()), Int(shot.size.height)) - y
        guard width > 0, height > 0 else { return }
        let target = to + y * toRow + x * 4
        if width == Int(part.width), height == Int(part.height) {
            for row in 0..<height { memcpy(target + row * toRow, first + row * fromRow, width * 4) }
            return
        }
        var input = vImage_Buffer(
            data: first, height: vImagePixelCount(part.height), width: vImagePixelCount(part.width), rowBytes: fromRow)
        var output = vImage_Buffer(
            data: target, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: toRow)
        vImageScale_ARGB8888(&input, &output, nil, vImage_Flags(kvImageNoFlags))
    }

    private func draw(_ mark: GUIRecordingMark, progress: Double, in context: CGContext) {
        let fade = 1 - max(0, progress - 0.6) / 0.4
        switch mark {
        case .click(let point), .scroll(let point):
            let center = shot.place(CGPoint(x: point.x * unit, y: point.y * unit))
            func circle(_ radius: CGFloat) -> CGRect {
                CGRect(x: center.x, y: center.y, width: 0, height: 0).insetBy(dx: -radius * unit, dy: -radius * unit)
            }
            let color = NSColor.systemOrange
            context.saveGState()
            context.clip(to: CGRect(origin: .zero, size: shot.size))
            context.setFillColor(color.withAlphaComponent(0.35 * fade).cgColor)
            context.fillEllipse(in: circle(9))
            context.setStrokeColor(color.withAlphaComponent(0.95 * fade).cgColor)
            context.setLineWidth(3 * unit)
            context.strokeEllipse(in: circle(10 + 18 * min(1, progress * 2.5)))
            context.restoreGState()
            if case .scroll = mark { caption("Scroll", fade: fade) }
        case .caption(let text):
            caption(text, fade: fade)
        }
    }

    /// A pill in the strip under the picture, smaller if it would be wider than that.
    private func caption(_ text: String, fade: Double) {
        func string(_ points: CGFloat) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: points, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(fade),
            ])
        }
        let inset = 12 * unit, room = size.width - 4 * unit - inset * 2
        let full = 17 * unit
        let line = string(full * min(1, room / string(full).size().width))
        let bounds = line.size()
        let strip = CGRect(x: 0, y: shot.size.height, width: size.width, height: size.height - shot.size.height)
        let pill = CGRect(x: strip.midX, y: strip.midY, width: 0, height: 0)
            .insetBy(dx: -bounds.width / 2 - inset, dy: -strip.height / 2 + 2 * unit)
        NSColor(white: 0.22, alpha: fade).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        line.draw(at: CGPoint(x: pill.minX + inset, y: strip.midY - bounds.height / 2))
    }
}

/// One recording of a session's apps on the virtual display: only their windows, never
/// another session's or the user's own screens. Ends once, for whichever reason comes first.
@MainActor
final class GUIRecorder: ObservableObject {
    /// Longest video, and longest wait for one (still stretches aren't recorded).
    static let maxVideo: TimeInterval = 5 * 60
    static let maxWall: TimeInterval = 30 * 60

    @Published private(set) var isRecording = true
    private let capture: Capture
    /// The apps in the video now.
    private var shown: GUICaptureScope
    /// The apps the last sweep asked for.
    private var wanted: GUICaptureScope
    private var updating = false
    private let displayID: CGDirectDisplayID
    private var finishing: Task<GUIRecording?, Never>?

    init(capture: Capture, displayID: CGDirectDisplayID, shown: GUICaptureScope) {
        self.capture = capture
        self.displayID = displayID
        self.shown = shown
        wanted = shown
        capture.whenEnded { [weak self] note in
            DispatchQueue.main.async { MainActor.assumeIsolated { _ = self?.finish(note: note) } }
        }
    }

    /// `windows` are the ones to show, in global points.
    static func start(displayID: CGDirectDisplayID, scope: GUICaptureScope, windows: [CGRect], isSmooth: Bool = false) async throws -> GUIRecorder {
        let (filter, shown) = try await VirtualDisplayCapture.filter(for: displayID, scope: scope)
        let capture = try Capture(file: GUIRecording.newFile(), filter: filter, displayID: displayID, windows: windows, isSmooth: isSmooth)
        do { try await capture.start() } catch {
            await capture.discard()
            throw error
        }
        return GUIRecorder(capture: capture, displayID: displayID, shown: shown)
    }

    func mark(_ mark: GUIRecordingMark) { if isRecording { capture.mark(mark) } }

    /// Follow the session's apps: one that starts later is in the video, one that left isn't.
    /// Called every second, so an app the system doesn't list yet, or an update that
    /// failed, gets another try.
    func follow(_ current: GUICaptureScope, windows: [CGRect]) {
        if isRecording { capture.follow(windows) }
        wanted = current
        guard isRecording, !updating, current != shown, !current.isEmpty else { return }
        updating = true
        Task {
            defer { updating = false }
            guard let (filter, listed) = try? await VirtualDisplayCapture.filter(for: displayID, scope: current),
                  // An app that left meanwhile must not be put back; the next sweep tries again.
                  isRecording, wanted == current, listed != shown, (try? await capture.update(filter)) != nil else { return }
            shown = listed
        }
    }

    /// Stop now, and save. Every caller gets the same result; the first one's note says why.
    @discardableResult
    func finish(note: String? = nil) -> Task<GUIRecording?, Never> {
        if let finishing { return finishing }
        isRecording = false
        let capture = capture
        // Before anything the caller does next, such as moving the windows away.
        capture.halt()
        let task = Task { () -> GUIRecording? in
            await capture.finish().map { GUIRecording(file: capture.file, duration: $0, note: note) }
        }
        finishing = task
        return task
    }

    /// The stream and the writer it feeds. Everything mutable is used on `queue` only.
    final class Capture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        private let queue = DispatchQueue(label: "pcode.gui-sandbox.recording", qos: .userInitiated)
        private let writer: GUIRecordingWriter
        /// Set once, in `init`, which has to pass itself to it.
        private var stream: SCStream!
        private var timer: DispatchSourceTimer?
        private let began = ProcessInfo.processInfo.systemUptime
        private var ended = false
        private var endedNote: String?
        private var onEnd: ((String) -> Void)?
        private let displayID: CGDirectDisplayID
        private let framesPerSecond: Double
        var file: URL { writer.file }

        init(file: URL, filter: SCContentFilter, displayID: CGDirectDisplayID, windows: [CGRect], isSmooth: Bool = false) throws {
            self.displayID = displayID
            framesPerSecond = isSmooth ? GUIRecordingWriter.smoothFramesPerSecond : GUIRecordingWriter.framesPerSecond
            // All of the display at its own pixels, cropped as it is written: a stream's crop
            // changes some frames after it is asked to, and a mark would land beside its place.
            let mode = CGDisplayCopyDisplayMode(displayID)
            let pixels = CGSize(width: mode?.pixelWidth ?? 3840, height: mode?.pixelHeight ?? 2160)
            let scale = mode.map { CGFloat($0.pixelWidth) / CGFloat(max(1, $0.width)) } ?? 2
            writer = try GUIRecordingWriter(file: file, shot: GUIRecordingShot(
                display: pixels, scale: scale, windows: Self.local(windows, on: displayID)))
            super.init()
            let config = SCStreamConfiguration()
            config.width = Int(pixels.width)
            config.height = Int(pixels.height)
            config.captureResolution = .best
            config.sourceRect = VirtualDisplayCapture.wholeDisplay(displayID)
            config.scalesToFit = true
            config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(framesPerSecond))
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.sRGB
            config.showsCursor = false
            config.queueDepth = 4  // The writer keeps the newest one, and each is 32 MB.
            stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        }

        func start() async throws {
            try await stream.startCapture()
            queue.async { [self] in
                guard !ended else { return }
                let timer = DispatchSource.makeTimerSource(queue: queue)
                let interval = 1 / framesPerSecond
                timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(Int(interval * 150)))
                timer.setEventHandler { [weak self] in self?.tick() }
                timer.resume()
                self.timer = timer
            }
        }

        /// Call `body` once, on the queue, when the recording has to end by itself, or
        /// straight away if it already has.
        func whenEnded(_ body: @escaping (String) -> Void) {
            queue.async { [self] in
                if let endedNote { body(endedNote) } else { onEnd = body }
            }
        }

        /// `windows` in global points.
        func follow(_ windows: [CGRect]) {
            let local = Self.local(windows, on: displayID)
            queue.async { if !self.ended { self.writer.follow(local) } }
        }

        private static func local(_ windows: [CGRect], on displayID: CGDirectDisplayID) -> [CGRect] {
            let origin = CGDisplayBounds(displayID).origin
            return windows.map { $0.offsetBy(dx: -origin.x, dy: -origin.y) }
        }

        func mark(_ mark: GUIRecordingMark) { queue.async { if !self.ended { self.writer.mark(mark) } } }

        func update(_ filter: SCContentFilter) async throws { try await stream.updateContentFilter(filter) }

        func push(_ pixels: CVPixelBuffer) {
            dispatchPrecondition(condition: .onQueue(queue))
            if !ended { writer.push(pixels) }
        }

        private func tick() {
            guard !ended else { return }
            let now = ProcessInfo.processInfo.systemUptime
            writer.tick(at: now)
            if writer.failed {
                end("The video file couldn't be written.")
            } else if writer.videoTime >= GUIRecorder.maxVideo || now - began >= GUIRecorder.maxWall {
                end("It reached the longest a recording can be.")
            }
        }

        private func end(_ note: String) {
            guard !ended else { return }
            ended = true
            endedNote = note
            timer?.cancel()
            onEnd?(note)
        }

        func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
            // An idle frame has no picture: nothing changed.
            guard type == .screen, let pixels = buffer.imageBuffer else { return }
            push(pixels)
        }

        func stream(_ stream: SCStream, didStopWithError error: Error) {
            queue.async { self.end("Screen capture stopped: \(error.localizedDescription)") }
        }

        /// Take no more frames, after the last action's result up to this moment.
        func halt() {
            queue.async { [self] in
                if !ended { writer.tick(at: ProcessInfo.processInfo.systemUptime) }
                ended = true
                timer?.cancel()
            }
        }

        /// Close the file, after `halt`. The stream stops on its own time: its frames are
        /// already ignored, and a slow stop must not hold up the agent.
        func finish() async -> TimeInterval? {
            Task { await stop() }
            // Once this runs, nothing on the queue touches the writer again.
            await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
            return await writer.finish()
        }

        /// Capture never started: leave no file behind.
        func discard() async {
            halt()
            _ = await finish()
        }

        private func stop() async {
            try? await stream.stopCapture()
            // The stream may hold its output, and this holds the stream.
            try? stream.removeStreamOutput(self, type: .screen)
        }

        #if DEBUG
        /// A frame without a screen, for tests.
        func feed(_ pixels: CVPixelBuffer) { queue.sync { push(pixels) } }
        #endif
    }
}
