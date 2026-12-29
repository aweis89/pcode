import AppKit
import CryptoKit
import Foundation
import Testing
@testable import Pcode

/// A pasted image is saved and named as pcode's `/paste-image` does it
/// (`src/pcode/prompt_images.py`), so the host attaches it.
struct PastedImageTests {
    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("pcode-pastes-\(UUID().uuidString)")
    }

    private func png(width: Int, height: Int) -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    @Test func savesUnderAContentHashWithPrivateMode() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = png(width: 4, height: 3)
        let pasted = try #require(PastedImage.save(data, directory: directory))
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(12)
        #expect(pasted.savedPath?.lastPathComponent == "paste-\(hash).png")
        #expect(pasted.unsendable == nil)
        #expect(try Data(contentsOf: pasted.savedPath!) == data)
        let attributes = try FileManager.default.attributesOfItem(atPath: pasted.savedPath!.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        // The same image keeps one file.
        #expect(PastedImage.save(data, directory: directory)?.savedPath == pasted.savedPath)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)
    }

    @Test func tiffIsConvertedToPNG() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tiff = try #require(NSBitmapImageRep(data: png(width: 2, height: 2))?.tiffRepresentation)
        let pasted = try #require(PastedImage.save(tiff, directory: directory))
        let saved = try Data(contentsOf: pasted.savedPath!)
        #expect(saved.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }

    @Test func oldPastesArePruned() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = directory.appendingPathComponent("paste-000000000000.png")
        let other = directory.appendingPathComponent("keep.png")
        for url in [old, other] {
            try Data("x".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -31 * 86400)], ofItemAtPath: url.path)
        }
        _ = PastedImage.save(png(width: 1, height: 1), directory: directory)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func tooManyPixelsIsShrunkToPasteSide() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pasted = try #require(PastedImage.save(png(width: 8100, height: 10), directory: directory))
        #expect(pasted.unsendable == nil)
        let rep = try #require(NSBitmapImageRep(data: try Data(contentsOf: pasted.savedPath!)))
        #expect(rep.pixelsWide == PastedImage.pasteSide)
        #expect(rep.pixelsHigh == 2)
    }

    @Test func unsendableReasonsMatchPcode() {
        #expect(PastedImage.unsendable(png(width: 8001, height: 1)) == "8001x1 pixels, and the limit is 8000 on a side")
        let big = Data(count: PastedImage.maxImageBytes + 1)
        #expect(PastedImage.unsendable(big) == "\(big.count) bytes, and the limit is 3932160")
    }

    @Test func referencesAbbreviateHomeAndQuoteSpaces() {
        let home = "/Users/me"
        #expect(PastedImage.reference(URL(fileURLWithPath: "/Users/me/.local/state/pcode/pastes/paste-a.png"), home: home)
            == "~/.local/state/pcode/pastes/paste-a.png")
        #expect(PastedImage.reference(URL(fileURLWithPath: "/tmp/My Shot.png"), home: home) == "\"/tmp/My Shot.png\"")
        #expect(PastedImage.reference(URL(fileURLWithPath: "/Users/meow/a.png"), home: home) == "/Users/meow/a.png")
    }

    @Test func insertionSpacing() {
        #expect(PastedImage.insertion("~/a.png", before: "") == "~/a.png ")
        #expect(PastedImage.insertion("~/a.png", before: "look ") == "~/a.png ")
        #expect(PastedImage.insertion("~/a.png", before: "look") == " ~/a.png ")
    }

    @Test func textWinsOverAnImage() {
        let board = NSPasteboard(name: .init("pcode-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        #expect(!PastedImage.prefersImage(board))
        board.declareTypes([.string, .png], owner: nil)
        board.setString("copied text", forType: .string)
        board.setData(png(width: 1, height: 1), forType: .png)
        #expect(!PastedImage.prefersImage(board))
        board.clearContents()
        board.setData(png(width: 1, height: 1), forType: .png)
        #expect(PastedImage.prefersImage(board))
    }

    @Test func asyncPasteSavesOffMainAndCallsBackOnMain() async {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = NSPasteboard(name: .init("pcode-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setData(png(width: 2, height: 2), forType: .png)
        let pasted: [PastedImage.Pasted] = await withCheckedContinuation { continuation in
            PastedImage.paste(from: board, directory: directory) { pasted in
                #expect(Thread.isMainThread)
                continuation.resume(returning: pasted)
            }
        }
        #expect(pasted.count == 1)
        #expect(pasted.first?.savedPath.map { FileManager.default.fileExists(atPath: $0.path) } == true)
        // No `.tmp` left behind.
        #expect((try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.count == 1)
    }

    @Test func pasteboardImageAndFiles() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = NSPasteboard(name: .init("pcode-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        #expect(!PastedImage.canPaste(board))
        #expect(PastedImage.paste(from: board, directory: directory).isEmpty)

        board.setData(png(width: 2, height: 2), forType: .png)
        #expect(PastedImage.canPaste(board))
        let pasted = PastedImage.paste(from: board, directory: directory)
        #expect(pasted.count == 1)
        #expect(pasted.first?.savedPath?.deletingLastPathComponent().lastPathComponent == directory.lastPathComponent)

        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: "/tmp/one.png") as NSURL, URL(fileURLWithPath: "/tmp/two words.jpg") as NSURL])
        let files = PastedImage.paste(from: board, directory: directory)
        #expect(files.map(\.reference) == ["/tmp/one.png", "\"/tmp/two words.jpg\""])
        #expect(files.allSatisfy { $0.savedPath == nil })
    }

    @Test func transientPathPredicate() {
        let shot = "/var/folders/ab/cd/T/TemporaryItems/NSIRD_screencaptureui_Xy12/Screenshot 2026-12-06 at 10.06.42 AM.png"
        #expect(PastedImage.isTransient(URL(fileURLWithPath: shot)))
        #expect(!PastedImage.isTransient(URL(fileURLWithPath: "/Users/me/Desktop/Screenshot.png")))
        #expect(!PastedImage.isTransient(URL(fileURLWithPath: "/var/folders/ab/cd/T/TemporaryItems/other.png")))
        #expect(!PastedImage.isTransient(URL(string: "https://example.com/TemporaryItems/NSIRD_x/a.png")!))
    }

    /// A screenshot thumbnail's file is gone soon after the drop, so it is
    /// copied into the pastes directory and that copy is what gets named.
    @Test func transientFileIsSavedAsAPaste() async throws {
        let directory = temporaryDirectory()
        let source = temporaryDirectory().appendingPathComponent("TemporaryItems/NSIRD_screencaptureui_test")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: source.deletingLastPathComponent().deletingLastPathComponent())
        }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let shot = source.appendingPathComponent("Screenshot 2026-12-06 at 10.06.42 AM.png")
        let data = png(width: 3, height: 2)
        try data.write(to: shot)
        let plain = URL(fileURLWithPath: "/tmp/one.png")

        let board = NSPasteboard(name: .init("pcode-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.writeObjects([shot as NSURL, plain as NSURL])
        let pasted: [PastedImage.Pasted] = await withCheckedContinuation { continuation in
            PastedImage.paste(from: board, directory: directory) { pasted in
                #expect(Thread.isMainThread)
                continuation.resume(returning: pasted)
            }
        }
        #expect(pasted.count == 2)
        let saved = try #require(pasted.first?.savedPath)
        #expect(saved.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL)
        #expect(pasted.first?.reference == PastedImage.reference(saved))
        #expect(try Data(contentsOf: saved) == data)
        #expect(pasted.last == PastedImage.Pasted(reference: "/tmp/one.png", savedPath: nil, unsendable: nil))

        // The synchronous path does the same, and an unreadable one keeps its path.
        board.clearContents()
        board.writeObjects([shot as NSURL])
        #expect(PastedImage.paste(from: board, directory: directory).first?.savedPath == saved)
        // Its path pasted as text means the picture too, but text that only mentions it is text.
        board.clearContents()
        board.setString(shot.path, forType: .string)
        #expect(PastedImage.transientPath(in: board)?.path == shot.path)
        #expect(PastedImage.paste(from: board, directory: directory).first?.savedPath == saved)
        board.clearContents()
        board.setString("See \(shot.path)", forType: .string)
        #expect(PastedImage.transientPath(in: board) == nil && !PastedImage.canPaste(board))
        board.clearContents()
        board.writeObjects([shot as NSURL])
        try FileManager.default.removeItem(at: shot)
        let gone = PastedImage.paste(from: board, directory: directory)
        #expect(gone == [PastedImage.Pasted(reference: PastedImage.reference(shot), savedPath: nil, unsendable: nil)])
    }

    /// A screen recording shares the thumbnail's folder; it is not read, just named.
    @Test func transientRecordingKeepsItsPath() throws {
        let directory = temporaryDirectory()
        let source = temporaryDirectory().appendingPathComponent("TemporaryItems/NSIRD_screencaptureui_test")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: source.deletingLastPathComponent().deletingLastPathComponent())
        }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let movie = source.appendingPathComponent("Recording.mov")
        try png(width: 3, height: 2).write(to: movie)
        let board = NSPasteboard(name: .init("pcode-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.writeObjects([movie as NSURL])
        let pasted = PastedImage.paste(from: board, directory: directory)
        #expect(pasted == [PastedImage.Pasted(reference: PastedImage.reference(movie), savedPath: nil, unsendable: nil)])
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    /// Said when the image is pasted, while there is still time to switch models.
    @Test @MainActor func pastingWarnsWhenTheModelTakesNoImages() throws {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        _ = session.editor
        func toast(_ reference: String, imageInput: Any) -> String? {
            session.receive("session_state", [["model": "zai:glm-5.3", "image_input": imageInput]], [:])
            session.showToast("before")
            session.insertPasted([.init(reference: reference, savedPath: nil, unsendable: nil)])
            return session.toast
        }
        #expect(toast("~/a.png", imageInput: true) == "before")
        #expect(toast("~/a.png", imageInput: NSNull()) == "before")
        #expect(toast("~/notes.txt", imageInput: false) == "before")
        #expect(toast("\"~/my shot.PNG\"", imageInput: false)?.contains("zai:glm-5.3 does not accept images") == true)
    }

    @Test @MainActor func explicitPasteImageShowsEmptyClipboardToastWhileImplicitPasteStaysSilent() {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let board = NSPasteboard(name: .init("pcode-empty-paste-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }

        // Empty pasteboard: implicit ⌘V path stays silent so text pasting is unaffected.
        board.clearContents()
        #expect(!session.pasteImage(from: board))
        #expect(session.toast == nil)

        // Explicit `+ → Paste Image` shows the same toast as `/paste-image`.
        #expect(!session.pasteImage(from: board, notifyIfEmpty: true))
        #expect(session.toast == "The clipboard holds no image.")

        // Text-only pasteboard also fails cleanly with the empty-clipboard toast when explicit.
        board.clearContents()
        board.setString("plain text", forType: .string)
        session.showToast("other")
        #expect(!session.pasteImage(from: board))
        #expect(session.toast == "other")
        #expect(!session.pasteImage(from: board, notifyIfEmpty: true))
        #expect(session.toast == "The clipboard holds no image.")
    }
}
