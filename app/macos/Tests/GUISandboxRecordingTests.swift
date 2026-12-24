import AppKit
import AVFoundation
import Testing
@testable import Pcode

/// The video an agent records of its apps, made here from drawn frames instead of a screen.
struct GUISandboxRecordingTests {
    private static func file() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("gui-test-\(UUID().uuidString).mp4")
    }

    private static func frame(gray: UInt8) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let size = VirtualDisplayGeometry.agentSize
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &made)
        let buffer = try #require(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), Int32(gray), CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    /// Run the writer from `start` for `seconds` of pretend time.
    private static func run(_ writer: GUIRecordingWriter, from start: TimeInterval, for seconds: TimeInterval) async throws {
        let ticks = Int(seconds * GUIRecordingWriter.framesPerSecond)
        for index in 0...ticks {
            writer.tick(at: start + Double(index) / GUIRecordingWriter.framesPerSecond)
            // Far faster than real time: let the encoder keep up.
            if index.isMultiple(of: 5) { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    private static func color(of file: URL, at seconds: TimeInterval, x: Int, y: Int) async throws -> NSColor {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        return try #require(NSBitmapImageRep(cgImage: image).colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
    }

    @Test func stillStretchesAreCutAndActionsStartTheClockAgain() {
        var clock = GUIRecordingClock()
        let started = clock.advance(to: 100, active: true)
        #expect(started)
        for tick in 1...600 { _ = clock.advance(to: 100 + Double(tick) / 10, active: false) }
        // A minute of nothing keeps only the still moment after the last change.
        #expect(abs(clock.videoTime - GUIRecordingClock.stillness) < 0.11)
        let before = clock.videoTime
        let resumed = clock.advance(to: 160.1, active: true)
        #expect(resumed)
        #expect(clock.videoTime - before <= 0.11)
        // A timer held up for seconds adds no jump.
        _ = clock.advance(to: 170, active: true)
        #expect(clock.videoTime - before <= 0.36)
    }

    @Test func captionsReadLikeTheKeys() {
        #expect(GUIRecordingMark.pressed("s", modifiers: ["cmd", "shift"]) == .caption("⇧⌘S"))
        #expect(GUIRecordingMark.pressed("return", modifiers: []) == .caption("⏎"))
        #expect(GUIRecordingMark.typed("hello\nworld", submit: true) == .caption("Type “hello world” ⏎"))
        #expect(GUIRecordingMark.typed(String(repeating: "a", count: 90), submit: false)
            == .caption("Type “\(String(repeating: "a", count: 40))…”"))
    }

    @Test func framesAndMarksBecomeAPlayablePrivateVideo() async throws {
        let file = Self.file()
        defer { try? FileManager.default.removeItem(at: file) }
        let writer = try GUIRecordingWriter(file: file)
        writer.push(try Self.frame(gray: 40))
        try await Self.run(writer, from: 0, for: 1)
        writer.mark(.click(CGPoint(x: 300, y: 200)))
        writer.mark(.caption("⌘S"))
        try await Self.run(writer, from: 1, for: 30)
        writer.push(try Self.frame(gray: 200))
        try await Self.run(writer, from: 31, for: 1)
        let seconds = try #require(await writer.finish())
        // 1 s, the marks and their still moment, then the last frame: not 32 s.
        #expect(seconds > 3 && seconds < 6)

        let asset = AVURLAsset(url: file)
        #expect(abs(try await asset.load(.duration).seconds - seconds) < 0.1)
        #expect(MarkdownImage.naturalSize(file) == VirtualDisplayGeometry.agentSize)
        #expect(MarkdownImage.thumbnail(file) != nil)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        // The click shows where it landed (measured from the top), soon after it happened.
        let marked = try await Self.color(of: file, at: 1.3, x: 300, y: 200)
        #expect(marked.redComponent > marked.blueComponent + 0.15)
        let mirrored = try await Self.color(of: file, at: 1.3, x: 300, y: 810 - 200)
        #expect(abs(mirrored.redComponent - mirrored.blueComponent) < 0.05)
        // It is gone again before the picture changes, and the last picture is kept.
        let cleared = try await Self.color(of: file, at: 2.6, x: 300, y: 200)
        #expect(abs(cleared.redComponent - cleared.blueComponent) < 0.05)
        #expect(try await Self.color(of: file, at: seconds - 0.2, x: 700, y: 400).redComponent > 0.6)
    }

    @Test func anEmptyRecordingLeavesNoFile() async throws {
        let file = Self.file()
        let writer = try GUIRecordingWriter(file: file)
        try await Self.run(writer, from: 0, for: 1)
        #expect(await writer.finish() == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func oldRecordingsAreDroppedAndNothingElse() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try GUIRecording.newFile(in: folder)
        let old = folder.appendingPathComponent("gui-old.mp4"), other = folder.appendingPathComponent("notes.mp4")
        for file in [first, old, other] { try Data("x".utf8).write(to: file) }
        for file in [old, other] {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -40 * 24 * 60 * 60)], ofItemAtPath: file.path)
        }
        _ = try GUIRecording.newFile(in: folder)
        #expect(FileManager.default.fileExists(atPath: first.path))
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func aFakeVideoIsUnavailable() throws {
        let file = Self.file()
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("not a video".utf8).write(to: file)
        #expect(MarkdownImage.naturalSize(file) == nil)
        #expect(MarkdownImage.thumbnail(file) == nil)
    }
}
