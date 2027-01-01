import AppKit
import AVFoundation
import AVKit
import Foundation
import Testing
import WebKit
@testable import Pcode

/// Pictures, sounds and documents in answers, beyond the still images `AnswerStabilityTests` covers.
@MainActor struct AnswerMediaTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("media-\(UUID().uuidString)")

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    private func write(_ name: String, _ text: String) throws -> URL {
        let file = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        return file
    }

    private func png(_ name: String, width: Int, height: Int) throws -> URL {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let file = folder.appendingPathComponent(name)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
        return file
    }

    private func pdf(_ name: String, pages: Int) throws -> URL {
        let file = folder.appendingPathComponent(name)
        var box = CGRect(x: 0, y: 0, width: 300, height: 400)
        let context = try #require(CGContext(file as CFURL, mediaBox: &box, nil))
        for _ in 0..<pages {
            context.beginPDFPage(nil)
            context.endPDFPage()
        }
        context.closePDF()
        return file
    }

    private func sound(_ name: String) throws -> URL {
        let file = folder.appendingPathComponent(name)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer)
        return file
    }

    private func transcript(_ markdown: [String]) -> (TranscriptScrollView, TranscriptDocumentView) {
        let scroll = TranscriptScrollView(
            typography: .shared, theme: .make(background: .black, foreground: .white))
        scroll.frame = CGRect(x: 0, y: 0, width: 720, height: 900)
        scroll.layoutSubtreeIfNeeded()
        let doc = scroll.transcriptDocumentView
        doc.pathLinkBaseDirectoriesProvider = { [folder] in [folder.path] }
        doc.setItems(markdown.enumerated().map { index, text in
            TranscriptItem(
                id: "p\(index)", payload: text.hasPrefix("> ")
                    ? .prompt(label: "", text: text, isSide: false)
                    : .prose(markdown: text, referenceDefinitions: "", copyMarkdown: nil))
        }, pinToBottom: true)
        return (scroll, doc)
    }

    @Test func eachKindOfFileHasAStillOrACard() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let drawing = try write("a.svg", "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 300 120'><path d='M0 0L300 120' stroke='black'/></svg>")
        #expect(MarkdownImage.naturalSize(drawing) == CGSize(width: 300, height: 120))
        let still = try #require(MarkdownImage.thumbnail(drawing))
        // Black lines on nothing need paper in a dark transcript and none in a light one.
        let ink = still.inkLightness
        #expect(MarkdownImageButton.backing(inkLightness: ink, isDark: true) == .white)
        #expect(MarkdownImageButton.backing(inkLightness: ink, isDark: false) == nil)

        let document = try pdf("a.pdf", pages: 3)
        #expect(MarkdownImage.naturalSize(document) == CGSize(width: 300, height: 400))
        #expect(MarkdownImage.thumbnail(document) != nil)
        #expect(MarkdownImage.detail(document) == "PDF · 3 pages")

        let files = [drawing, document, try sound("a.wav"), try write("a.webm", "x"),
                     try write("fake.mp3", "x"), try write("fake.pdf", "x"), try write("fake.svg", "x"),
                     folder.appendingPathComponent("gone.csv"), folder]
        // A row gives its files a moment to be measured, which a busy machine can overrun.
        var extents = MarkdownImage.Previews()(files, row: "r").map(\.extent)
        for _ in 0..<50 where extents.contains(.unknown) { extents = MarkdownImage.Previews()(files, row: "r").map(\.extent) }
        #expect(extents == [
            .size(CGSize(width: 300, height: 120)), .size(CGSize(width: 300, height: 400)), .card, .card,
            .unavailable, .unavailable, .unavailable, .unavailable, .unavailable,
        ])
    }

    @Test func expandingGrowsThePictureInPlaceAndShrinksBack() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        // A row waits 50 ms for a picture's size, and the first PNG a process reads on a busy
        // machine can take longer.
        _ = MarkdownImage.naturalSize(try png("phone.png", width: 400, height: 900))
        let (scroll, doc) = transcript(["![Phone](phone.png)", "After"])
        defer { withExtendedLifetime(scroll) {} }
        let row = try #require(doc.mountedRow(forItemID: "p0") as? ProseRowView)
        let button = try #require(row.imageButtons.first)
        let before = doc.layoutEngine.entries[1].yOffset
        let layer = try #require(button.layer)
        #expect(layer.cornerRadius == 8 && layer.masksToBounds && layer.borderWidth == 1)
        #expect(layer.borderColor?.alpha == 0.15)
        #expect(button.frame.height == MarkdownImage.maxHeight)
        #expect(button.preview.canExpand(fitting: button.columnWidth))
        button.onToggleExpanded?()
        // The same view, so a clip playing in it carries on.
        #expect(row.imageButtons.first === button)
        #expect(button.frame.height == MarkdownImage.maxExpandedHeight)
        #expect(doc.layoutEngine.entries[1].yOffset == before + MarkdownImage.maxExpandedHeight - MarkdownImage.maxHeight)
        button.onToggleExpanded?()
        #expect(button.frame.height == MarkdownImage.maxHeight)
        #expect(doc.layoutEngine.entries[1].yOffset == before)
        // An icon already at its own size has nothing to gain.
        let icon = MarkdownImage.Preview(file: folder, extent: .size(CGSize(width: 32, height: 32)))
        #expect(!icon.canExpand(fitting: 700))
    }

    @Test func theLargeViewStepsThroughTheAnswersFiles() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try png("one.png", width: 40, height: 40)
        let second = try pdf("two.pdf", pages: 1)
        let (scroll, doc) = transcript([
            "![One](one.png)", "Text ![Gone](gone.png)", "![Two](two.pdf)", "> Next", "![One](one.png)"])
        let row = try #require(doc.mountedRow(forItemID: "p0") as? ProseRowView)
        let files = doc.answerMedia(around: row)
        #expect(files.map(\.lastPathComponent) == ["one.png", "two.pdf"])

        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView?.addSubview(scroll)
        #expect(WorkspacePreview.showMedia(files, at: 0, from: scroll))
        let preview = try #require(WorkspacePreview.active(in: window))
        let viewer = try #require(preview.subviews.first as? MediaViewer)
        #expect(viewer.shown.file.path == first.path)
        func press(_ keyCode: UInt16) throws -> Bool {
            viewer.handles(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode)))
        }
        #expect(try press(124))
        #expect(viewer.shown.file.path == second.path)
        // A click the document has no use for stays in the large view.
        viewer.layoutSubtreeIfNeeded()
        let stage = try #require(viewer.shown.view)
        viewer.mouseDown(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: stage.convert(CGPoint(x: stage.bounds.midX, y: stage.bounds.midY), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1)))
        #expect(WorkspacePreview.active(in: window) === preview)
        // Escape has to work over a document too, which takes the keyboard.
        #expect(try press(53))
        #expect(WorkspacePreview.active(in: window) == nil)
    }

    /// A picture arriving holds a quiet panel until it is decoded, and nothing below it moves.
    /// One already in the answer, as after scrolling back, has no panel to fade.
    @Test func onlyAnArrivingPictureHoldsAPlaceholder() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        func placeholders(_ doc: TranscriptDocumentView, _ id: String) throws -> (MarkdownImageButton, Int) {
            let row = try #require(doc.mountedRow(forItemID: id) as? ProseRowView)
            let button = try #require(row.imageButtons.first)
            return (button, button.subviews.filter { $0 is MediaPlaceholder }.count)
        }
        _ = try png("shot.png", width: 400, height: 240)
        let (scroll, doc) = transcript(["Earlier", "![Shot](shot.png)"])
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        scroll.paneActivityProvider = { .init(isActive: true, isOnScreen: true, isCovered: false) }
        window.contentView = scroll
        defer { window.contentView = nil }
        scroll.refreshPaneActiveState()
        doc.reveals.paceMode = .typed
        doc.layoutSubtreeIfNeeded()
        #expect(try placeholders(doc, "p1").1 == 0)

        doc.beginStreamingTurn(prompt: "Show me")
        doc.appendCompleteMessage(id: "m", markdown: "Here it is:\n\n![Shot](shot.png)\n\nDone.")
        doc.layoutSubtreeIfNeeded()
        let index = try #require(doc.items.lastIndex { $0.plainText.hasPrefix("![") })
        let (button, held) = try placeholders(doc, doc.items[index].id)
        #expect(held == 1)
        let below = doc.layoutEngine.entries[index + 1].yOffset
        for _ in 0..<300 where button.image == nil || button.subviews.contains(where: { $0 is MediaPlaceholder }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(button.image != nil)
        #expect(!button.subviews.contains { $0 is MediaPlaceholder })
        #expect(doc.layoutEngine.entries[index + 1].yOffset == below)
    }

    @Test func aPictureStaysPutWhenAnotherIsWrittenAfterIt() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try png("one.png", width: 40, height: 40)
        _ = try png("two.png", width: 60, height: 40)
        let (scroll, doc) = transcript(["- ![One](one.png)"])
        defer { withExtendedLifetime(scroll) {} }
        func update(_ markdown: String) {
            doc.upsertItem(TranscriptItem(
                id: "p0", payload: .prose(markdown: markdown, referenceDefinitions: "", copyMarkdown: nil)), reveal: false)
            doc.layoutSubtreeIfNeeded()
        }
        let row = try #require(doc.mountedRow(forItemID: "p0") as? ProseRowView)
        let first = try #require(row.imageButtons.first)
        update("- ![One](one.png)\n- ![Two](two.png)")
        #expect(row.imageButtons.map(\.file.lastPathComponent) == ["one.png", "two.png"])
        #expect(row.imageButtons.first === first)
        update("- ![Two](two.png)")
        #expect(row.imageButtons.map(\.file.lastPathComponent) == ["two.png"])
        #expect(first.superview == nil)
        #expect(row.subviews.filter { $0 is MarkdownImageButton }.count == 1)
    }

    private static func key(
        _ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    /// A tall clip and a wide one: the controls are under the picture, whatever its shape.
    @Test(arguments: [CGSize(width: 400, height: 860), CGSize(width: 1200, height: 600)])
    func theLargeViewKeepsAClipsControlsOffItsPicture(_ shape: CGSize) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("clip.mp4")
        try await TestClip.write(to: file, width: shape.width, height: shape.height)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let viewer = MediaViewer(files: [file], index: 0, player: nil, ask: { _ in })
        viewer.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
        window.contentView = viewer
        defer {
            viewer.close()
            window.contentView = nil
        }
        let view = try #require(viewer.shown.view as? AVPlayerView)
        let bar = try #require(viewer.bar), player = try #require(viewer.player)
        player.isMuted = true
        for _ in 0..<300 where view.videoBounds.isEmpty || view.frame.width > 990 || player.currentItem?.status != .readyToPlay {
            try await Task.sleep(for: .milliseconds(10))
            viewer.layoutSubtreeIfNeeded()
        }
        let picture = viewer.convert(view.videoBounds, from: view)
        #expect(picture.width > 200 && picture.height > 200)
        #expect(bar.frame.minY >= picture.maxY && viewer.bounds.contains(bar.frame))
        #expect(!view.frame.intersects(bar.frame))
        #expect(view.controlsStyle == .none && !bar.isHidden)

        // Space and the arrows, which AVKit ignores without controls of its own.
        #expect(viewer.focusTarget === view && view.acceptsFirstResponder)
        player.pause()
        view.keyDown(with: try Self.key("l", code: 37, in: window))
        #expect(player.rate > 0)
        view.keyDown(with: try Self.key(" ", code: 49, in: window))
        #expect(player.rate == 0)
        await player.seek(to: CMTime(value: 1, timescale: 1), toleranceBefore: .zero, toleranceAfter: .zero)
        view.keyDown(with: try Self.key("\u{F703}", code: 124, in: window))
        for _ in 0..<200 where player.currentTime().seconds <= 1 { try await Task.sleep(for: .milliseconds(10)) }
        // Its next frame, where the picture next changes.
        #expect(player.currentTime().seconds > 1 && player.currentTime().seconds < 2.5)

        // A box to ask about stays on the picture, so never on the controls.
        viewer.toggleArea()
        viewer.layoutSubtreeIfNeeded()
        let limits = try #require(viewer.area?.limits)
        #expect(limits.maxY <= bar.frame.minY && abs(limits.height - picture.height) < 1)
        viewer.toggleArea()

        // Trimming is AVKit's, and its handles go under the picture too. Then the bar is back.
        viewer.trim()
        let trimmer = try #require(viewer.trimmer)
        viewer.layoutSubtreeIfNeeded()
        #expect(bar.isHidden && trimmer.controlsStyle == .inline && trimmer.player === player)
        #expect(!trimmer.frame.intersects(view.frame) && viewer.bounds.contains(trimmer.frame))
        #expect(viewer.handles(try Self.key("\u{1B}", code: 53, in: window)))
        viewer.layoutSubtreeIfNeeded()
        let again = try #require(viewer.shown.view as? AVPlayerView)
        #expect(viewer.trimmer == nil && again.controlsStyle == .none)
        #expect(viewer.bar?.isHidden == false && viewer.player === player)
    }

    /// The viewer in a window, with its one file read and laid out.
    private func openViewer(_ file: URL) async throws -> (MediaViewer, NSWindow) {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let viewer = MediaViewer(files: [file], index: 0, player: nil, ask: { _ in })
        viewer.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        window.contentView = viewer
        viewer.player?.isMuted = true
        for _ in 0..<500 where viewer.resizer.isHidden || viewer.resizer.content.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
            viewer.layoutSubtreeIfNeeded()
        }
        try #require(!viewer.resizer.isHidden)
        return (viewer, window)
    }

    /// Drag the resizer from `start` by `by`, in the viewer's coordinates.
    private func drag(_ viewer: MediaViewer, in window: NSWindow, from start: CGPoint, by: CGVector) throws {
        #expect(viewer.hitTest(viewer.superview!.convert(start, from: viewer)) === viewer.resizer)
        func send(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: viewer.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let end = CGPoint(x: start.x + by.dx, y: start.y + by.dy)
        viewer.resizer.mouseDown(with: try send(.leftMouseDown, start))
        viewer.resizer.mouseDragged(with: try send(.leftMouseDragged, end))
        viewer.resizer.mouseUp(with: try send(.leftMouseUp, end))
    }

    @Test func aClipIsSizedByItsEdges() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("clip.mp4")
        try await TestClip.write(to: file, width: 400, height: 300)
        let (viewer, window) = try await openViewer(file)
        defer { viewer.close(); window.contentView = nil }
        var isDismissed = false
        viewer.onDismiss = { isDismissed = true }
        let view = try #require(viewer.shown.view), opened = view.frame
        // The middle stays put, so the corner stays under the pointer.
        try drag(viewer, in: window, from: CGPoint(x: opened.maxX, y: opened.maxY), by: CGVector(
            dx: -80, dy: -80 * opened.height / opened.width))
        #expect(abs(view.frame.maxX - (opened.maxX - 80)) < 2 && abs(view.frame.midX - opened.midX) < 1)
        #expect(abs(view.frame.width / view.frame.height - opened.width / opened.height) < 0.02)
        #expect(viewer.resizer.content.width < opened.width)
        // It opened as big as there is room for, so it grows back to that and no further.
        let left = view.frame
        try drag(viewer, in: window, from: CGPoint(x: left.minX - 4, y: left.midY), by: CGVector(dx: -2000, dy: 0))
        #expect(view.frame == opened && viewer.bounds.contains(view.frame))
        #expect(try #require(viewer.bar).frame.minY >= view.frame.maxY)
        #expect(viewer.handles(try Self.key("-", code: 27, in: window)) && view.frame.width < opened.width)
        #expect(viewer.handles(try Self.key("0", code: 29, in: window)) && view.frame == opened)
        #expect(!isDismissed)
        // Marking a part of it has the edges to itself.
        viewer.toggleArea()
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.resizer.isHidden)
        viewer.toggleArea()
        viewer.layoutSubtreeIfNeeded()
        #expect(!viewer.resizer.isHidden)
    }

    @Test func aPageKeepsItsLinesWhenSized() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("page.html")
        try Data("<meta name=viewport content='width=400, height=300'><body><p id=p>\(String(repeating: "Some words that wrap. ", count: 20))</p>".utf8)
            .write(to: file)
        let (viewer, window) = try await openViewer(file)
        defer { viewer.close(); window.contentView = nil }
        let page = try #require(viewer.shown.view as? WebPageView)
        #expect(page.frame.size == CGSize(width: 400, height: 300))
        func lines() async throws -> Int {
            let script = """
                const r = document.createRange(); r.selectNodeContents(document.getElementById('p'));
                return new Set([...r.getClientRects()].map(b => Math.round(b.top))).size
                """
            for _ in 0..<300 {
                if let count = try? await page.callAsyncJavaScript(script, contentWorld: .defaultClient) as? Int, count > 1 { return count }
                try await Task.sleep(for: .milliseconds(10))
            }
            return 0
        }
        let before = try await lines()
        #expect(before > 1)
        try drag(viewer, in: window, from: CGPoint(x: page.frame.maxX, y: page.frame.maxY), by: CGVector(dx: 130, dy: 97))
        #expect(page.frame.width > 640 && page.pageZoom > 1.6)
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await lines() == before)
        // The size keys are this view's even when it can't grow, never the text's under it.
        let shortcut = try Self.key("0", code: 29, modifiers: .command, in: window)
        #expect(viewer.handles(shortcut) && page.pageZoom == 1)
        viewer.close()
        #expect(viewer.handles(shortcut))
    }

    /// The window's own key monitor runs before the large view's, and would size the text under it.
    @Test func theSizeKeysLeaveTheTextUnderTheLargeViewAlone() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let controller = WorkspaceController(workspace: Workspace(ghostty: ghostty))
        let window = try #require(controller.window), content = try #require(window.contentView)
        let size = Typography.shared.size
        defer { Typography.shared.size = size }
        #expect(WorkspacePreview.showMedia([try png("a.png", width: 600, height: 300)], at: 0, from: content))
        let viewer = try #require(WorkspacePreview.active(in: window)?.subviews.first as? MediaViewer)
        for _ in 0..<500 where viewer.resizer.isHidden || viewer.resizer.content.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
            viewer.layoutSubtreeIfNeeded()
        }
        let opened = viewer.resizer.content.width
        #expect(opened > 0)
        // Sent by the app, so both monitors run in their real order.
        let smaller = try Self.key("-", code: 27, modifiers: .command, in: window)
        NSApp.sendEvent(smaller)
        #expect(viewer.resizer.content.width < opened && Typography.shared.size == size)
        #expect(WorkspacePreview.dismissActive(in: window))
        NSApp.sendEvent(smaller)
        #expect(Typography.shared.size < size)
    }

    /// A phone's page, taller than the window: it scrolls, so it can still grow wider.
    @Test func aPageTallerThanTheWindowStillGrows() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try write("phone.html", "<meta name=viewport content='width=390, height=1400'><p>Hello</p>")
        let (viewer, window) = try await openViewer(file)
        defer { viewer.close(); window.contentView = nil }
        let page = try #require(viewer.shown.view as? WebPageView), opened = page.frame
        #expect(opened.width == 390 && opened.height < 800)
        // It has the keyboard, so a plain key is the page's.
        #expect(!viewer.handles(try Self.key("+", code: 24, in: window)))
        #expect(viewer.handles(try Self.key("+", code: 24, modifiers: .command, in: window)))
        #expect(page.frame.width == 468 && page.frame.height == opened.height && page.pageZoom == 1.2)
    }

    @Test func aPictureIsSizedByItsEdges() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try png("wide.png", width: 600, height: 300)
        let (viewer, window) = try await openViewer(file)
        defer { viewer.close(); window.contentView = nil }
        let opened = viewer.resizer.content
        #expect(opened.width > 900)
        try drag(viewer, in: window, from: CGPoint(x: opened.maxX + 3, y: opened.midY), by: CGVector(dx: -opened.width / 4, dy: 0))
        #expect(abs(viewer.resizer.content.width - opened.width / 2) < 6)
        #expect(abs(viewer.resizer.content.midX - opened.midX) < 2)
        // In a smaller window it is still half of whole, not cropped.
        viewer.setFrameSize(CGSize(width: 700, height: 800))
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.resizer.content.width < 360 && viewer.resizer.content.width > 300)
        viewer.setFrameSize(CGSize(width: 1200, height: 800))
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.handles(try Self.key("0", code: 29, in: window)))
        #expect(abs(viewer.resizer.content.width - opened.width) < 1)
    }

    @Test func aSoundKeepsAVKitsControls() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let viewer = MediaViewer(files: [try sound("a.wav")], index: 0, player: nil, ask: nil)
        defer { viewer.close() }
        viewer.player?.isMuted = true
        #expect((viewer.shown.view as? AVPlayerView)?.controlsStyle == .inline)
        #expect(viewer.bar == nil)
        let card = MarkdownImage.Preview(file: folder.appendingPathComponent("a.wav"), extent: .card)
        #expect(card.size(fitting: 900) == MarkdownImage.cardSize)
        #expect(MarkdownImageButton(preview: card).bar == nil)
    }

    /// ffmpeg leaves such a clip when it cuts one: 0.2 seconds in before there is a picture.
    @Test func aClipWhoseFirstFrameComesLateHasAStillAndPlays() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("late.mp4")
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        // Dark first, then light for long enough to have other frames that are easier to reach.
        for index in 0..<150 {
            let time = 0.2 + Double(index) / 30
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &made)
            let buffer = try #require(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), index == 0 ? 30 : 220, CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            try #require(adaptor.append(buffer, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        let still = try #require(MarkdownImage.thumbnail(file))
        let color = try #require(NSBitmapImageRep(cgImage: still).colorAt(x: 100, y: 100)?.usingColorSpace(.sRGB))
        #expect(color.redComponent < 0.3)

        // Play works before the still has loaded.
        let button = MarkdownImageButton(preview: .init(file: file, extent: .size(CGSize(width: 320, height: 240))))
        #expect(!button.isShowing)
        button.bar?.playButton.performClick(nil)
        #expect(button.player != nil && button.bar?.superview === button)
        button.player?.pause()
    }

    @Test func askingNamesTheFileAndTheMoment() throws {
        let clip = URL(fileURLWithPath: "/tmp/cut.mp4")
        let time = CMTime(seconds: 72.4, preferredTimescale: 600)
        #expect(MediaActions.quote(clip, at: time)?.text == "cut.mp4 at 1:12.40 (/tmp/cut.mp4)")
        #expect(MediaActions.quote(clip)?.text == "cut.mp4 (/tmp/cut.mp4)")
        #expect(MarkdownImage.timestamp(3725) == "1:02:05")
        #expect(MarkdownImage.timestamp(.nan) == "0:00")
    }

    @Test func viewerHeaderClearsTitlebarAndHidesDetailInNarrowWidths() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try sound("very-long-recording-name-from-narrow-split-audit-session.wav")
        let second = try sound("second-recording-name.wav")
        let viewer = MediaViewer(files: [first, second], index: 0, player: nil, ask: { _ in })
        defer { viewer.close() }
        viewer.player?.isMuted = true

        // Wide layout keeps title and detail visible with proper top clearance.
        viewer.frame = CGRect(x: 0, y: 0, width: 920, height: 600)
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.headerFrame.minY >= MediaViewer.headerTopInset)
        #expect(!viewer.isDetailHidden)

        // Narrow split hides secondary detail caption so title and action controls never crowd.
        viewer.frame = CGRect(x: 0, y: 0, width: 320, height: 600)
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.headerFrame.minY >= MediaViewer.headerTopInset)
        #expect(viewer.isDetailHidden)
    }

    @Test func workspacePreviewDoneButtonClearsWindowTitlebarChrome() throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false)
        let source = NSView(frame: CGRect(x: 0, y: 0, width: 700, height: 500))
        window.contentView = source
        defer { _ = WorkspacePreview.dismissActive(in: window) }

        WorkspacePreview.show(NSAttributedString(string: "preview body"), background: .black, from: source)
        let preview = try #require(WorkspacePreview.active(in: window))
        preview.layoutSubtreeIfNeeded()
        let done = try #require(preview.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Done" })
        // In non-flipped coordinates, top distance from overlay's top edge is `bounds.maxY - done.frame.maxY`.
        let topDistance = preview.bounds.maxY - done.frame.maxY
        #expect(topDistance >= WorkspacePreview.topControlClearance - 0.5)
    }
}
