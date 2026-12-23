import AppKit
import CryptoKit
import Foundation
import Testing
@testable import Pcode

/// A pasted image is saved and named as pcode's `/paste-image` does it
/// (`src/pcode/prompt_images.py`), so the host attaches it.
struct PCodePastedImageTests {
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
        let pasted = try #require(PCodePastedImage.save(data, directory: directory))
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(12)
        #expect(pasted.savedPath?.lastPathComponent == "paste-\(hash).png")
        #expect(pasted.unsendable == nil)
        #expect(try Data(contentsOf: pasted.savedPath!) == data)
        let attributes = try FileManager.default.attributesOfItem(atPath: pasted.savedPath!.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        // The same image keeps one file.
        #expect(PCodePastedImage.save(data, directory: directory)?.savedPath == pasted.savedPath)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)
    }

    @Test func tiffIsConvertedToPNG() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tiff = try #require(NSBitmapImageRep(data: png(width: 2, height: 2))?.tiffRepresentation)
        let pasted = try #require(PCodePastedImage.save(tiff, directory: directory))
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
        _ = PCodePastedImage.save(png(width: 1, height: 1), directory: directory)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func tooManyPixelsIsShrunkToPasteSide() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pasted = try #require(PCodePastedImage.save(png(width: 8100, height: 10), directory: directory))
        #expect(pasted.unsendable == nil)
        let rep = try #require(NSBitmapImageRep(data: try Data(contentsOf: pasted.savedPath!)))
        #expect(rep.pixelsWide == PCodePastedImage.pasteSide)
        #expect(rep.pixelsHigh == 2)
    }

    @Test func unsendableReasonsMatchPcode() {
        #expect(PCodePastedImage.unsendable(png(width: 8001, height: 1)) == "8001x1 pixels, and the limit is 8000 on a side")
        let big = Data(count: PCodePastedImage.maxImageBytes + 1)
        #expect(PCodePastedImage.unsendable(big) == "\(big.count) bytes, and the limit is 3932160")
    }

    @Test func referencesAbbreviateHomeAndQuoteSpaces() {
        let home = "/Users/me"
        #expect(PCodePastedImage.reference(URL(fileURLWithPath: "/Users/me/.local/state/pcode/pastes/paste-a.png"), home: home)
            == "~/.local/state/pcode/pastes/paste-a.png")
        #expect(PCodePastedImage.reference(URL(fileURLWithPath: "/tmp/My Shot.png"), home: home) == "\"/tmp/My Shot.png\"")
        #expect(PCodePastedImage.reference(URL(fileURLWithPath: "/Users/meow/a.png"), home: home) == "/Users/meow/a.png")
    }

    @Test func insertionSpacing() {
        #expect(PCodePastedImage.insertion("~/a.png", before: "") == "~/a.png ")
        #expect(PCodePastedImage.insertion("~/a.png", before: "look ") == "~/a.png ")
        #expect(PCodePastedImage.insertion("~/a.png", before: "look") == " ~/a.png ")
    }

    @Test func textWinsOverAnImage() {
        let board = NSPasteboard(name: .init("pcode-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        #expect(!PCodePastedImage.prefersImage(board))
        board.declareTypes([.string, .png], owner: nil)
        board.setString("copied text", forType: .string)
        board.setData(png(width: 1, height: 1), forType: .png)
        #expect(!PCodePastedImage.prefersImage(board))
        board.clearContents()
        board.setData(png(width: 1, height: 1), forType: .png)
        #expect(PCodePastedImage.prefersImage(board))
    }

    @Test func asyncPasteSavesOffMainAndCallsBackOnMain() async {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = NSPasteboard(name: .init("pcode-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setData(png(width: 2, height: 2), forType: .png)
        let pasted: [PCodePastedImage.Pasted] = await withCheckedContinuation { continuation in
            PCodePastedImage.paste(from: board, directory: directory) { pasted in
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
        #expect(!PCodePastedImage.canPaste(board))
        #expect(PCodePastedImage.paste(from: board, directory: directory).isEmpty)

        board.setData(png(width: 2, height: 2), forType: .png)
        #expect(PCodePastedImage.canPaste(board))
        let pasted = PCodePastedImage.paste(from: board, directory: directory)
        #expect(pasted.count == 1)
        #expect(pasted.first?.savedPath?.deletingLastPathComponent().lastPathComponent == directory.lastPathComponent)

        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: "/tmp/one.png") as NSURL, URL(fileURLWithPath: "/tmp/two words.jpg") as NSURL])
        let files = PCodePastedImage.paste(from: board, directory: directory)
        #expect(files.map(\.reference) == ["/tmp/one.png", "\"/tmp/two words.jpg\""])
        #expect(files.allSatisfy { $0.savedPath == nil })
    }

    @Test func transientPathPredicate() {
        let shot = "/var/folders/ab/cd/T/TemporaryItems/NSIRD_screencaptureui_Xy12/Screenshot 2026-12-06 at 10.06.42 AM.png"
        #expect(PCodePastedImage.isTransient(URL(fileURLWithPath: shot)))
        #expect(!PCodePastedImage.isTransient(URL(fileURLWithPath: "/Users/me/Desktop/Screenshot.png")))
        #expect(!PCodePastedImage.isTransient(URL(fileURLWithPath: "/var/folders/ab/cd/T/TemporaryItems/other.png")))
        #expect(!PCodePastedImage.isTransient(URL(string: "https://example.com/TemporaryItems/NSIRD_x/a.png")!))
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
        let pasted: [PCodePastedImage.Pasted] = await withCheckedContinuation { continuation in
            PCodePastedImage.paste(from: board, directory: directory) { pasted in
                #expect(Thread.isMainThread)
                continuation.resume(returning: pasted)
            }
        }
        #expect(pasted.count == 2)
        let saved = try #require(pasted.first?.savedPath)
        #expect(saved.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL)
        #expect(pasted.first?.reference == PCodePastedImage.reference(saved))
        #expect(try Data(contentsOf: saved) == data)
        #expect(pasted.last == PCodePastedImage.Pasted(reference: "/tmp/one.png", savedPath: nil, unsendable: nil))

        // The synchronous path does the same, and an unreadable one keeps its path.
        board.clearContents()
        board.writeObjects([shot as NSURL])
        #expect(PCodePastedImage.paste(from: board, directory: directory).first?.savedPath == saved)
        try FileManager.default.removeItem(at: shot)
        let gone = PCodePastedImage.paste(from: board, directory: directory)
        #expect(gone == [PCodePastedImage.Pasted(reference: PCodePastedImage.reference(shot), savedPath: nil, unsendable: nil)])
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
        let pasted = PCodePastedImage.paste(from: board, directory: directory)
        #expect(pasted == [PCodePastedImage.Pasted(reference: PCodePastedImage.reference(movie), savedPath: nil, unsendable: nil)])
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    /// Said when the image is pasted, while there is still time to switch models.
    @Test @MainActor func pastingWarnsWhenTheModelTakesNoImages() throws {
        let session = PCodeComposerSession(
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
}
