import AppKit
import AVFoundation
import ScreenCaptureKit
import Testing
@testable import Pcode

/// The video an agent records of its apps, made here from drawn frames instead of a screen.
struct GUISandboxRecordingTests {
    private static func file() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("gui-test-\(UUID().uuidString).mp4")
    }

    /// The virtual display's pixels, two to a point.
    private static let display = CGSize(width: 3840, height: 2160)
    /// A phone-shaped window, in points.
    private static let phone = CGRect(x: 100, y: 60, width: 400, height: 860)

    private static func writer(_ file: URL, windows: [CGRect] = [phone]) throws -> GUIRecordingWriter {
        try GUIRecordingWriter(file: file, shot: GUIRecordingShot(display: display, scale: 2, windows: windows))
    }

    private static func frame(gray: UInt8) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let size = display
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
        let writer = try Self.writer(file)
        writer.push(try Self.frame(gray: 40))
        try await Self.run(writer, from: 0, for: 1)
        // In the agent's space: 300, 200 there is 800, 533 on the display.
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
        // The window and its margin at the display's own pixels, and a strip for captions.
        #expect(MarkdownImage.naturalSize(file) == CGSize(width: 864, height: 1784 + 96))
        #expect(MarkdownImage.thumbnail(file) != nil)

        try await Self.expectPlaysOverItsStill(file)

        // Trimming saves the picked part, over an existing file too, and leaves the clip alone.
        let copy = Self.file()
        defer { try? FileManager.default.removeItem(at: copy) }
        try Data("old".utf8).write(to: copy)
        let range = CMTimeRange(
            start: CMTime(seconds: 0.5, preferredTimescale: 600), duration: CMTime(seconds: 1, preferredTimescale: 600))
        try await MediaTrim.save(range, of: file, to: copy)
        #expect(abs(try await AVURLAsset(url: copy).load(.duration).seconds - 1) < 0.15)
        // Not even when asked to, under whatever name.
        let alias = Self.file()
        defer { try? FileManager.default.removeItem(at: alias) }
        try FileManager.default.linkItem(at: file, to: alias)
        for original in [file, alias] {
            await #expect(throws: MediaTrim.Failure.original) { try await MediaTrim.save(range, of: file, to: original) }
        }
        #expect(abs(try await AVURLAsset(url: file).load(.duration).seconds - seconds) < 0.1)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        // The click shows where it landed (measured from the top), soon after it happened.
        let marked = try await Self.color(of: file, at: 1.3, x: 632, y: 445)
        #expect(marked.redComponent > marked.blueComponent + 0.15)
        let mirrored = try await Self.color(of: file, at: 1.3, x: 632, y: 1784 - 445)
        #expect(abs(mirrored.redComponent - mirrored.blueComponent) < 0.05)
        // Its ring is as much bigger as the picture is: 2.67 pixels to one of the agent's.
        let ring = try await Self.color(of: file, at: 1.9, x: 632 + 74, y: 445)
        #expect(ring.redComponent > ring.blueComponent + 0.3)
        // The caption is under the app, not on it.
        #expect(try await Self.color(of: file, at: 1.3, x: 432, y: 1784 + 10).redComponent > 0.12)
        #expect(abs(try await Self.color(of: file, at: 1.3, x: 432, y: 1784 - 20).redComponent - 0.16) < 0.05)
        // It is gone again before the picture changes, and the last picture is kept.
        let cleared = try await Self.color(of: file, at: 2.6, x: 632, y: 445)
        #expect(abs(cleared.redComponent - cleared.blueComponent) < 0.05)
        #expect(try await Self.color(of: file, at: seconds - 0.2, x: 700, y: 400).redComponent > 0.6)
    }

    @Test func theShotIsTheWindowsAtTheDisplaysOwnPixels() {
        let shot = GUIRecordingShot(display: Self.display, scale: 2, windows: [Self.phone])
        #expect(shot.crop == CGRect(x: 168, y: 88, width: 864, height: 1784))
        #expect(shot.size == shot.crop.size)
        #expect(shot.place(CGPoint(x: 800, y: 533)) == CGPoint(x: 632, y: 445))
        // Two windows: both, and what is between them.
        let two = GUIRecordingShot(display: Self.display, scale: 2, windows: [Self.phone, CGRect(x: 900, y: 100, width: 301, height: 201)])
        #expect(two.crop.contains(CGRect(x: 200, y: 120, width: 800, height: 1720)))
        #expect(two.crop.contains(CGRect(x: 1800, y: 200, width: 602, height: 402)))
        // The encoder needs even sizes, whatever the windows' are, and nothing past the display.
        for width in [1.0, 333.3, 500.5, 1919, 5000] {
            let odd = GUIRecordingShot(display: Self.display, scale: 2, windows: [CGRect(x: 11.5, y: 7, width: width, height: width / 2)])
            #expect(Int(odd.size.width) % 2 == 0 && Int(odd.size.height) % 2 == 0)
            #expect(odd.size.width >= 480 && odd.size.width <= 3840 && odd.size.height >= 320 && odd.size.height <= 2160)
        }
        // With no window up yet, or only one on another screen, everything.
        for windows in [[], [CGRect(x: -900, y: 0, width: 400, height: 400)]] {
            #expect(GUIRecordingShot(display: Self.display, scale: 2, windows: windows).size == Self.display)
        }
    }

    @Test func aCloseUpIsThePhoneAtEveryPixel() throws {
        let phone = CGRect(x: 24, y: 24, width: 289, height: 650)
        let shot = try #require(GUIRecordingShot.closeUp(display: Self.display, scale: 2, windows: [phone]))
        #expect(shot.part == CGRect(x: 8, y: 8, width: 321, height: 682))
        #expect(shot.size == CGSize(width: 642, height: 1364))
        // A big window is shrunk to what is still read as it is, in the same shape.
        let whole = try #require(GUIRecordingShot.closeUp(display: Self.display, scale: 2, windows: [CGRect(x: 0, y: 0, width: 1920, height: 1080)]))
        #expect(whole.size == CGSize(width: 2000, height: 1125))
        #expect(GUIRecordingShot.closeUp(display: Self.display, scale: 2, windows: []) == nil)
    }

    @Test func theShotFollowsWindowsWithoutChangingSize() {
        var shot = GUIRecordingShot(display: Self.display, scale: 2, windows: [Self.phone])
        let start = shot
        // Smaller, or gone for a moment: nothing moves.
        shot.follow([Self.phone.insetBy(dx: 40, dy: 40)])
        shot.follow([])
        #expect(shot == start)
        // Moved: the same size, somewhere else.
        shot.follow([Self.phone.offsetBy(dx: 700, dy: 20)])
        #expect(shot.size == start.size && shot.crop.size == start.size)
        #expect(shot.crop.contains(CGRect(x: 1600, y: 160, width: 800, height: 1720)))
        // A second window that doesn't fit beside it: both, smaller, with the shape kept.
        let wide = CGRect(x: 900, y: 100, width: 900, height: 600)
        shot.follow([Self.phone, wide])
        #expect(shot.size == start.size)
        #expect(shot.crop.contains(CGRect(x: 200, y: 120, width: 3400, height: 1720)))
        #expect(abs(shot.crop.width / shot.crop.height - shot.size.width / shot.size.height) < 0.001)
        let corner = shot.place(CGPoint(x: shot.crop.maxX, y: shot.crop.maxY))
        #expect(abs(corner.x - shot.size.width) < 0.01 && abs(corner.y - shot.size.height) < 0.01)
        // It closes: back to every pixel.
        shot.follow([Self.phone])
        #expect(shot.crop.size == start.size)
    }

    @Test func aWindowThatMovesMidRecordingTakesThePictureAndItsMarksAlong() async throws {
        let file = Self.file()
        defer { try? FileManager.default.removeItem(at: file) }
        let writer = try Self.writer(file)
        writer.push(try Self.frame(gray: 120))
        try await Self.run(writer, from: 0, for: 1)
        // Off the right edge of where it was, then so big it has to shrink.
        writer.follow([Self.phone.offsetBy(dx: 1000, dy: 0)])
        writer.mark(.click(CGPoint(x: 975, y: 200)))  // 2600, 533: 600 into the window.
        try await Self.run(writer, from: 1, for: 3)
        writer.follow([CGRect(x: 0, y: 0, width: 1920, height: 1080)])
        try await Self.run(writer, from: 4, for: 1)
        let seconds = try #require(await writer.finish())
        #expect(MarkdownImage.naturalSize(file) == CGSize(width: 864, height: 1880))
        let marked = try await Self.color(of: file, at: 1.3, x: 432, y: 445)
        #expect(marked.redComponent > marked.blueComponent + 0.15)
        // The whole display fits the width, with nothing above and below it.
        #expect(try await Self.color(of: file, at: seconds - 0.2, x: 432, y: 892).redComponent > 0.3)
        #expect(try await Self.color(of: file, at: seconds - 0.2, x: 432, y: 60).redComponent < 0.1)
    }

    @Test func anEmptyRecordingLeavesNoFile() async throws {
        let file = Self.file()
        let writer = try Self.writer(file)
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

    /// The player went under the still at first: sound, and a picture that never moved.
    @MainActor private static func expectPlaysOverItsStill(_ file: URL) async throws {
        let button = MarkdownImageButton(preview: .init(
            file: file, extent: .size(CGSize(width: 864, height: 1880))))
        button.frame = CGRect(origin: .zero, size: button.preview.size(fitting: 640))
        let window = NSWindow(contentRect: button.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView?.addSubview(button)
        for _ in 0..<200 where !button.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        button.bar?.playButton.performClick(nil)
        button.player?.isMuted = true
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(button.subviews.last is AnswerPlayerView)
        button.showControls(true)
        #expect(button.subviews.last is MediaControls)
        // The large view takes over the same player, still paused where the reader stopped it.
        let player = try #require(button.player)
        player.pause()
        await player.seek(to: CMTime(seconds: 1, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(button.openLarge())
        let viewer = try #require(WorkspacePreview.active(in: window)?.subviews.first as? MediaViewer)
        #expect(viewer.player === player && player.rate == 0)
        // Its row scrolling away must not stop what plays there.
        #expect(button.player == nil)
        #expect(WorkspacePreview.dismissActive(in: window))
        // A click on the picture opens it there too, playing.
        #expect(button.clickName.hasPrefix("Open "))
        button.performClick(nil)
        let opened = try #require(WorkspacePreview.active(in: window)?.subviews.first as? MediaViewer)
        opened.player?.isMuted = true
        #expect(opened.player?.rate == 1 && button.player == nil)
        opened.player?.pause()
        await opened.player?.seek(to: CMTime(seconds: 1, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(WorkspacePreview.dismissActive(in: window))
        // Back in the answer it goes on from there.
        button.bar?.playButton.performClick(nil)
        let again = try #require(button.player)
        again.isMuted = true
        for _ in 0..<200 where again.currentTime().seconds < 0.9 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(again.currentTime().seconds >= 0.9)
        // One is heard at a time, whichever button started it.
        // Its own start has to be over first: the last to start is the one that plays.
        for _ in 0..<200 where again.timeControlStatus != .playing { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        let other = try #require(MediaPlayer(file))
        other.isMuted = true
        other.play()
        for _ in 0..<200 where again.rate != 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(again.rate == 0 && other.rate != 0)
        other.leave()
        // Off screen it stops.
        button.removeFromSuperview()
        #expect(button.player == nil)
        // A new cut under the same name starts from its beginning.
        try #require(MediaPlayer(file)).leave(at: CMTime(seconds: 1, preferredTimescale: 600))
        let kept = try #require(MediaPlayer(file))
        for _ in 0..<200 where kept.currentTime().seconds < 0.9 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(kept.currentTime().seconds >= 0.9)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: file.path)
        let recut = try #require(MediaPlayer(file))
        try await Task.sleep(for: .milliseconds(300))
        #expect(recut.currentTime() == .zero)
    }

    @Test func aFakeVideoIsUnavailable() throws {
        let file = Self.file()
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("not a video".utf8).write(to: file)
        #expect(MarkdownImage.naturalSize(file) == nil)
        #expect(MarkdownImage.thumbnail(file) == nil)
    }

    @Test func ticksTooCloseTogetherKeepTheFileAndTheLastFrame() async throws {
        let file = Self.file()
        defer { try? FileManager.default.removeItem(at: file) }
        let writer = try Self.writer(file)
        writer.push(try Self.frame(gray: 40))
        try await Self.run(writer, from: 0, for: 1)
        // Closer than one step of the video's clock, and the last thing that happens.
        for (step, gray) in [(1, 90), (2, 200)] as [(Int, UInt8)] {
            writer.push(try Self.frame(gray: gray))
            writer.tick(at: 1 + Double(step) * 0.0002)
        }
        let seconds = try #require(await writer.finish())
        #expect(try await Self.color(of: file, at: seconds - 0.02, x: 700, y: 400).redComponent > 0.6)
    }

    /// A sandbox whose session "s" has one (made-up) app and is recording it.
    @MainActor private static func recording(pid: pid_t = getpid()) throws -> (GUISandbox, GUISandboxSession, URL) {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = GUISandbox(display: VirtualDisplay(backend: NoDisplay()), defaults: suite)
        sandbox.isLocked = { false }
        sandbox.access = .ask
        let session = sandbox.session("s", directory: "/tmp")
        session.admit(pid, name: "App", simulator: true)  // Never quit by the sandbox.
        let file = file()
        let capture = try GUIRecorder.Capture(file: file, filter: SCContentFilter(), displayID: 0, windows: [])
        capture.feed(try frame(gray: 40))
        session.recorder = GUIRecorder(capture: capture, displayID: 0, shown: GUICaptureScope(pids: [pid]))
        return (sandbox, session, file)
    }

    @Test @MainActor func losingTheLastAppEndsTheRecordingAndItCanBeCollected() async throws {
        let (sandbox, session, file) = try Self.recording()
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(session.recorder?.isRecording == true)
        session.forget(getpid())
        #expect(session.recorder?.isRecording == false)
        // No permission in tests, and none is needed to collect it.
        let reply = await sandbox.perform("record", params: ["on": false], session: session)
        #expect(reply["path"] as? String == file.path)
        #expect((reply["message"] as? String)?.contains("The app is gone.") == true)
        let again = await sandbox.perform("record", params: ["on": false], session: session)
        #expect(again["ok"] as? Bool == false)
    }

    @Test @MainActor func theUserIsKeptOutOfARecordingUntilTheyTakeOver() async throws {
        let (sandbox, session, file) = try Self.recording()
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(!session.offersTakeOver)
        #expect(session.blocksUser() && session.offersTakeOver)
        #expect(!session.userDriving)  // Nothing reached the app, so nothing holds the agent off.
        session.paused = true
        #expect(!session.blocksUser())
        #expect(sandbox.status(session)["uncollected"] as? Bool == true)
        let reply = await sandbox.perform("record", params: ["on": false], session: session)
        #expect(reply["path"] as? String == file.path)
        #expect((reply["message"] as? String)?.contains("The user took the app over.") == true)
        #expect(sandbox.status(session)["uncollected"] as? Bool == false)
    }

    @Test @MainActor func anAppInTheUsersHandsIsNotClosed() async throws {
        let (sandbox, session, file) = try Self.recording()
        defer { try? FileManager.default.removeItem(at: file) }
        session.paused = true
        let refused = await sandbox.perform("close", params: [:], session: session)
        #expect(refused["code"] as? String == "paused")
        #expect(!session.apps.isEmpty)
        session.paused = false
        let reply = await sandbox.perform("close", params: [:], session: session)
        #expect(reply["ok"] as? Bool == true && session.apps.isEmpty)
    }

    @Test @MainActor func turningTheSandboxOffKeepsTheRecordingForItsSession() async throws {
        let (sandbox, session, file) = try Self.recording()
        defer { try? FileManager.default.removeItem(at: file) }
        sandbox.access = .off
        #expect(session.recorder?.isRecording == false)
        let next = sandbox.session("s", directory: "/tmp")
        #expect(next !== session)
        let reply = await sandbox.perform("record", params: ["on": false], session: next)
        #expect(reply["path"] as? String == file.path)
        #expect((reply["message"] as? String)?.contains("turned off") == true)
    }

    @Test @MainActor func closingAfterTheAppQuitHandsOverTheRecording() async throws {
        // A process that has exited: its number belongs to nobody.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        let (sandbox, session, file) = try Self.recording(pid: process.processIdentifier)
        defer { try? FileManager.default.removeItem(at: file) }
        let pid = NSNumber(value: process.processIdentifier)
        let refused = await sandbox.perform("close", params: ["pid": pid], session: session)
        #expect((refused["error"] as? String)?.contains("recording") == true)
        let reply = await sandbox.perform("close", params: [:], session: session)
        #expect(reply["ok"] as? Bool == true)
        #expect(reply["path"] as? String == file.path)
        #expect(session.recorder == nil)
    }
}

private final class NoDisplay: VirtualDisplayBackend {
    func create(name: String, size: CGSize) -> Result<(id: CGDirectDisplayID, handle: AnyObject), VirtualDisplayError> {
        .failure(.init(description: "none"))
    }
    func place(_ id: CGDirectDisplayID, at origin: CGPoint) {}
    func physicalDisplayBounds(excluding id: CGDirectDisplayID?) -> [CGRect] { [] }
    func bounds(of id: CGDirectDisplayID) -> CGRect { .zero }
    func existingDisplay() -> CGDirectDisplayID? { nil }
    func isOnline(_ id: CGDirectDisplayID) -> Bool { false }
    func requestFromProvider() -> Bool { false }
    func withCreationLock<T>(_ body: () -> T) -> T { body() }
}
