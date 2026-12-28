import AppKit
import AVKit
import Testing
@testable import Pcode

/// A `compare` block of two clips, played as one.
@MainActor struct ClipComparisonTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("clips-\(UUID().uuidString)")

    private func spec(_ before: String, _ after: String, view: String = "") -> ComparisonSpec? {
        guard case .comparison(let spec)? = TranscriptFigure.of(
            language: "compare", code: "\(view)Before: \(before)\nAfter: \(after)") else { return nil }
        return spec
    }

    /// Each gray is on for that many thirtieths of a second, the first from `start` on.
    @discardableResult private func clip(
        _ name: String, _ grays: [(gray: Int32, frames: Int)], start: Int = 0, size: CGSize = CGSize(width: 320, height: 240)
    ) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var index = start
        for (gray, frames) in grays {
            for _ in 0..<frames {
                var made: CVPixelBuffer?
                CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &made)
                let buffer = try #require(made)
                CVPixelBufferLockBaseAddress(buffer, [])
                memset(CVPixelBufferGetBaseAddress(buffer), gray, CVPixelBufferGetDataSize(buffer))
                CVPixelBufferUnlockBaseAddress(buffer, [])
                while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
                try #require(adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30)))
                index += 1
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(index), timescale: 30))
        await writer.finishWriting()
        return file
    }

    /// How light each half is at `seconds`, from 0 to 1.
    private func halves(_ pair: ClipPair, at seconds: Double) throws -> [CGFloat] {
        let generator = AVAssetImageGenerator(asset: pair.asset)
        generator.videoComposition = pair.layout
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let picture = NSBitmapImageRep(cgImage: try generator.copyCGImage(
            at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil))
        return try [0.25, 0.75].map { x in
            try #require(picture.colorAt(x: Int(CGFloat(picture.pixelsWide) * x), y: picture.pixelsHigh / 2)?
                .usingColorSpace(.sRGB)).redComponent
        }
    }

    @Test func twoClipsAreAComparisonButAClipAndAPictureAreNot() {
        #expect(spec("/a.mp4", "/b.mov")?.hasClips == true)
        #expect(spec("/a.png", "/b.png")?.hasClips == false)
        #expect(spec("/a.mp4", "/b.png") == nil)
        #expect(spec("/a.mp3", "/b.mp3") == nil)
        // Whatever view was asked for, they are next to each other.
        #expect(spec("/a.mp4", "/b.mp4", view: "view: slider\n") != nil)
        // Three clips also form a valid clip comparison.
        let triple = TranscriptFigure.of(
            language: "compare", code: "One: /a.mp4\nTwo: /b.mp4\nThree: /c.mp4")
        if case .comparison(let tripleSpec)? = triple {
            #expect(tripleSpec.hasClips && tripleSpec.sides.count == 3)
            let threeSizes: [CGSize?] = Array(repeating: CGSize(width: 320, height: 240), count: 3)
            let panes = ClipPair.panes(in: CGRect(origin: .zero, size: ClipPair.size(threeSizes)), sizes: threeSizes)
            #expect(panes.count == 3)
            #expect(panes[0].maxX < panes[1].minX && panes[1].maxX < panes[2].minX)
        } else {
            #expect(Bool(false), "expected 3-clip comparison")
        }
    }

    @Test func theyRunTogetherAndTheShorterOneWaits() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let short = try await clip("short.mp4", [(30, 6), (220, 6)])
        // As when ffmpeg cuts one: nothing to show for the first 0.2 seconds.
        let long = try await clip("long.mp4", [(220, 6), (30, 18)], start: 6)
        let pair = try #require(ClipPair([short, long]))
        #expect(abs(pair.asset.duration.seconds - 1) < 0.02)
        #expect(pair.layout.renderSize == ClipPair.size([CGSize(width: 320, height: 240), CGSize(width: 320, height: 240)]))
        func isLight(at seconds: Double) throws -> [Bool] { try halves(pair, at: seconds).map { $0 > 0.5 } }
        #expect(try isLight(at: 0) == [false, true])
        #expect(try isLight(at: 0.3) == [true, true])
        #expect(try isLight(at: 0.5) == [true, false])
        // The short one, over since 0.4, still shows its last picture.
        #expect(try isLight(at: 0.95) == [true, false])
        #expect(pair.still(maxPixels: 400) != nil)
        // One that is gone leaves the other to play, beside plain gray.
        let half = try #require(ClipPair([short, folder.appendingPathComponent("gone.mp4")]))
        // How gray depends on the clip's own color space.
        #expect((0.25..<0.5).contains(try halves(half, at: 0)[1]))
        #expect(ClipPair([folder.appendingPathComponent("gone.mp4")]) == nil)
    }

    @Test func playingItInTheAnswerMovesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let size = CGSize(width: 320, height: 240)
        let before = try await clip("a.mp4", [(30, 15)]), after = try await clip("b.mp4", [(220, 15)])
        let made = try #require(spec(before.path, after.path))
        let row = FigureRowView(frame: CGRect(x: 0, y: 0, width: 700, height: 400))
        func configure() -> CGFloat {
            row.configure(
                figure: .comparison(made), sourceLength: 10, sizes: [size, size], width: 700,
                theme: .make(background: .black, foreground: .white), draws: true, ask: nil)
        }
        let height = configure()
        #expect(height == FigureRowView.height(of: .comparison(made), sizes: [size, size], width: 700))
        let clips = try #require(row.clips)
        #expect(row.comparison == nil && row.layoutControl == nil)
        let window = NSWindow(contentRect: row.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView?.addSubview(row)
        clips.layoutSubtreeIfNeeded()
        #expect(clips.bar.frame.maxY == clips.bounds.height && clips.bounds.height == height)
        #expect(row.namedActions.map(\.0) == ["Play", "Open large view"])

        #expect(!clips.bar.enlargeButton.isHidden && MediaPlayerBar().onEnlarge == nil)
        clips.bar.playButton.performClick(nil)
        let player = try #require(clips.player)
        #expect(player.actionAtItemEnd == .none)
        #expect(configure() == height && row.clips === clips && clips.player === player)
        // At the end it starts over, and plays on.
        for _ in 0..<200 where player.currentTime().seconds < 0.3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(player.currentTime().seconds >= 0.3)
        for _ in 0..<200 where player.currentTime().seconds >= 0.3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(player.currentTime().seconds < 0.3 && player.rate == 1)

        // Backward, it stops at the start.
        player.rate = -1
        for _ in 0..<200 where player.rate != 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(player.rate == 0 && player.currentTime().seconds < 0.1)

        // Off screen it stops, and goes back to its still.
        player.play()
        row.removeFromSuperview()
        #expect(player.rate == 0 && clips.player == nil && clips.bar.player == nil)

        // With width expansion enabled on a clip comparison, the overlay pill stays hidden while
        // unhovered and unexpanded (so it cannot steal clicks) yet remains exposed to VoiceOver,
        // and becomes visible once expanded.
        let wideRow = FigureRowView(frame: CGRect(x: 0, y: 0, width: 700, height: 400))
        _ = wideRow.configure(
            figure: .comparison(made), sourceLength: 10, sizes: [size, size], width: 700,
            theme: .make(background: .black, foreground: .white), draws: true, ask: nil,
            canExpandWidth: true, isWidthExpanded: false, onToggleWidth: {})
        #expect(wideRow.expandButton.isHidden)
        #expect(wideRow.namedActions.map(\.0).contains(BlockActionButton.expandWidthTitle))
        _ = wideRow.configure(
            figure: .comparison(made), sourceLength: 10, sizes: [size, size], width: 900,
            theme: .make(background: .black, foreground: .white), draws: true, ask: nil,
            canExpandWidth: true, isWidthExpanded: true, onToggleWidth: {})
        #expect(!wideRow.expandButton.isHidden)
        #expect(wideRow.namedActions.map(\.0).contains(BlockActionButton.collapseWidthTitle))
    }

    @Test func theLargeViewTakesThePlayerAndAsksAboutTheMoment() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let size = CGSize(width: 320, height: 240)
        let files = try await [clip("a.mp4", [(30, 30)]), clip("b.mp4", [(220, 30)])]
        let made = try #require(spec(files[0].path, files[1].path))
        let player = try #require(MediaPlayer(comparing: files))
        var asked: ComposerQuote?
        let viewer = MediaViewer(clips: made, sizes: [size, size], player: player) { asked = $0 }
        viewer.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.player === player && viewer.bar?.isExact == true)
        let stage = try #require(viewer.shown.view)
        let whole = ClipPair.size([size, size])
        #expect(abs(stage.frame.width / stage.frame.height - whole.width / whole.height) < 0.02)
        #expect(viewer.focusTarget === stage)
        #expect(ComparisonView.quote(made, at: CMTime(value: 1, timescale: 4))?.text.hasSuffix("Both at 0:00.25") == true)
        var isDismissed = false
        viewer.onDismiss = { isDismissed = true }
        #expect(viewer.handles(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))))
        #expect(isDismissed)
        viewer.close()
        #expect(player.rate == 0 && asked == nil)
    }
}
