import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// Pictures a prompt names, drawn as pills and thumbnails over the paths that stay in its text.
@MainActor struct PromptImagesTests {
    private let folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prompt-images-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    private func png(_ name: String) throws -> String {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 30, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let file = folder.appendingPathComponent(name)
        try #require(rep.representation(using: .png, properties: [:])).write(to: file)
        return file.path
    }

    private func editor(_ text: String) -> ComposerEditorView {
        let editor = ComposerEditorView()
        editor.replaceText(with: text)
        return editor
    }

    @Test func findsWhatTheHostAttaches() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let one = try png("one.png"), spaced = try png("two words.png")
        let text = "Compare (\(one)), \"\(spaced)\" and \(one). Not ./near.png or /gone/missing.png"
        let found = PromptImages.references(in: text)
        #expect(found.map(\.label) == ["Image 1", "Image 2", "Image 1"])
        #expect(found.map { (text as NSString).substring(with: $0.range) } == [one, "\"\(spaced)\"", one])
        // A path the agent was only told about isn't a picture the message came with.
        #expect(PromptImages.files(in: text).isEmpty)
        PromptImages.noteSent(text)
        #expect(PromptImages.files(in: text).map(\.path) == [one, spaced])
        #expect(PromptImages.displayText(text)
            == "Compare (Image 1), Image 2 and Image 1. Not ./near.png or /gone/missing.png")
        // Quoted and fenced text is not a request.
        #expect(PromptImages.references(in: "Why?\n\n> \(one)\n\n```\n\(one)\n```").isEmpty)
        // A paste keeps its label after it is cleaned up.
        let paste = PastedImage.pastesDirectory.appendingPathComponent("paste-gone.png").path
        #expect(PromptImages.references(in: paste).count == 1)
    }

    @Test func theEditorTreatsAPictureAsOneThing() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let one = try png("one.png"), two = try png("two.png")
        let editor = editor("See \(one) and \(two) ")
        let view = editor.textView
        #expect(view.images.map(\.number) == [1, 2])
        let first = view.images[0].range
        // The caret passes over it, and a selection takes it whole.
        view.setSelectedRange(NSRange(location: first.location, length: 0))
        view.setSelectedRange(NSRange(location: first.location + 1, length: 0))
        #expect(view.selectedRange().location == NSMaxRange(first))
        view.setSelectedRange(NSRange(location: NSMaxRange(first) - 1, length: 0))
        #expect(view.selectedRange().location == first.location)
        view.setSelectedRange(NSRange(location: 0, length: first.location + 5))
        #expect(view.selectedRange().length == NSMaxRange(first))
        // One key deletes it, and what is left is counted again.
        view.setSelectedRange(NSRange(location: NSMaxRange(first), length: 0))
        view.deleteBackward(nil)
        #expect(view.string == "See  and \(two) ")
        #expect(view.images.map(\.number) == [1])
        view.removeImages(of: URL(fileURLWithPath: two))
        #expect(view.string == "See  and ")
    }

    @Test func typingBesideAPictureLeavesItsPathAlone() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let one = try png("one.png")
        let view = editor("\(one) hi").textView
        view.allowsUndo = true
        view.setSelectedRange(NSRange(location: 0, length: 0))
        for key in ["X", "Y"] { view.insertText(key, replacementRange: NSRange(location: NSNotFound, length: 0)) }
        #expect(view.string == "XY \(one) hi")
        #expect(view.selectedRange().location == 2)
        #expect(view.images.count == 1)
        // Return, and a paste, earlier in the line.
        view.setSelectedRange(NSRange(location: 3, length: 0))
        view.insertNewlineIgnoringFieldEditor(nil)
        #expect(view.string == "XY \n\(one) hi")
        #expect(view.selectedRange().location == 4)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.insertText("Some longer pasted words ", replacementRange: NSRange(location: 0, length: 0))
        #expect(view.selectedRange().location == 25)
        #expect(view.images.count == 1)
        // Straight after it.
        view.setSelectedRange(NSRange(location: NSMaxRange(view.images[0].range), length: 0))
        view.insertText("s", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.string.hasSuffix("\(one) s hi"))
    }

    @Test func viTakesAPictureWhole() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let one = try png("one.png")
        let view = editor("a \(one) b").textView
        view.viReplace(NSRange(location: 2, length: 1), with: "")
        #expect(view.string == "a  b")
    }

    @Test func aLongDraftWithAPictureStaysQuick() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let one = try png("one.png")
        let log = (0..<250).map { "2026-12-26 12:00:00 worker \($0) finished its batch of work" }.joined(separator: "\n")
        let clock = ContinuousClock()
        let editor = editor("")
        let took = clock.measure {
            editor.replaceText(with: "\(one)\n\(log)")
            _ = editor.contentHeight
        }
        #expect(editor.textView.images.count == 1)
        // Parsing once per paragraph took over a second.
        #expect(took < .milliseconds(500))
    }

    @Test func theEditorDrawsAPillAndKeepsThePath() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let one = try png("a-name-long-enough-to-need-another-line-of-its-own-in-any-editor.png")
        let editor = editor("See \(one) now")
        let storage = try #require(editor.textView.textContentStorage)
        let whole = NSRange(location: 0, length: (editor.textView.string as NSString).length)
        let paragraph = try #require(editor.textContentStorage(storage, textParagraphWith: whole))
        #expect(paragraph.attributedString.length == whole.length)
        #expect(paragraph.attributedString.attribute(.attachment, at: 4, effectiveRange: nil) is NSTextAttachment)
        #expect(editor.textView.string.contains(one))
        #expect(abs(editor.contentHeight - self.editor("See it now").contentHeight) <= 2)
    }

    @Test func aSentPromptShowsThePictureAndKeepsItsHeightWithoutIt() throws {
        let one = try png("one.png")
        PromptImages.noteSent("Why is \(one) clipped?")
        func height() throws -> (CGFloat, PromptRowView) {
            let scroll = TranscriptScrollView(typography: .shared, theme: .make(background: .black, foreground: .white))
            scroll.frame = CGRect(x: 0, y: 0, width: 720, height: 900)
            scroll.layoutSubtreeIfNeeded()
            let doc = scroll.transcriptDocumentView
            doc.setItems([
                TranscriptItem(id: "p", payload: .prompt(label: "", text: "Why is \(one) clipped?", isSide: false)),
            ], pinToBottom: true)
            defer { withExtendedLifetime(scroll) {} }
            return (doc.layoutEngine.entries[0].height, try #require(doc.mountedRow(forItemID: "p") as? PromptRowView))
        }
        let (before, row) = try height()
        #expect(row.imageGrid.thumbnails.map(\.file.path) == [one])
        #expect(row.textView.textContentStorage.attributedString?.string == "Why is Image 1 clipped?")
        #expect(before > ThumbnailGrid.single.height)
        try FileManager.default.removeItem(at: folder)
        #expect(try height().0 == before)
    }

    /// The debug snapshots mirror an AppKit view inside SwiftUI, so ask AppKit itself.
    @Test func aThumbnailIsTheRightWayUp() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let picture = NSImage(size: CGSize(width: 90, height: 60), flipped: true) { rect in
            NSColor.blue.setFill()
            rect.fill()
            NSColor.red.setFill()
            CGRect(x: 0, y: 0, width: 90, height: 30).fill()
            return true
        }
        let file = folder.appendingPathComponent("flag.tiff")
        try #require(picture.tiffRepresentation).write(to: file)
        struct Host: NSViewRepresentable {
            let view: ThumbnailView
            func makeNSView(context: Context) -> ThumbnailView { view }
            func updateNSView(_ view: ThumbnailView, context: Context) {}
        }
        let thumbnail = ThumbnailView(file: file)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 90, height: 60), styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: ScrollView(.horizontal) { Host(view: thumbnail).frame(width: 90, height: 60) })
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        let shot = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: shot)
        let top = try #require(shot.colorAt(x: shot.pixelsWide / 2, y: shot.pixelsHigh / 4)?.usingColorSpace(.sRGB))
        #expect(top.redComponent > 0.6 && top.blueComponent < 0.4)
    }
}
