import CoreGraphics
import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers

@testable import PcodeMobile

/// The files on the Mac that an answer shows.
struct MediaReferenceTests {
    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        let name, markdown: String
        let files: [String]
        var testDescription: String { name }
    }

    struct Comparison: Decodable, Sendable, CustomTestStringConvertible {
        let name, code: String
        /// The label, path and description of each.
        let sides: [[String]]?
        var testDescription: String { name }
    }

    private struct Fixture: Decodable { let cases: [Case] }
    private struct Comparisons: Decodable { let blocks: [Comparison] }
    private final class Anchor {}

    private static func load<Value: Decodable>(_ name: String) -> Value? {
        guard let url = Bundle(for: Anchor.self).url(forResource: name, withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    static let cases = (load("media_cases") as Fixture?)?.cases ?? []
    static let comparisons = (load("compare_cases") as Comparisons?)?.blocks ?? []

    private static func files(_ blocks: [MarkdownBlock]) -> [String] {
        blocks.flatMap { block -> [String] in
            switch block {
            case .file(let reference, _): [reference.path]
            case .list(let items): items.flatMap { MediaReference.split($0.text).files.map(\.path) }
            case .quote(_, let blocks): files(blocks)
            case .code("compare", let code, _):
                ComparisonSpec(lines: ChartSpec.lines(of: code))?.sides.map(\.path) ?? []
            default: []
            }
        }
    }

    @Test func onlyFinishedDrawingsRecoverTheirFollowingProse() {
        let drawing = "<svg><box>Start</box></svg>"
        let source = "```svg\n" + drawing + "\n\n### Next\n\nKeep going."
        #expect(MarkdownBlock.parse(source) == [.code("svg", drawing), .heading(3, "Next"), .text("Keep going.")])
        #expect(MarkdownBlock.parse(source, isStreaming: true).count == 1)
        #expect(MarkdownBlock.parse(source, isQuoted: true).count == 1)
    }

    @Test func theFixturesLoad() { #expect(Self.cases.count > 8 && Self.comparisons.count > 4) }

    /// As `compare_block.py` reads it, which is how the Mac knows whose files to send.
    @Test(arguments: comparisons)
    func readsAComparisonAsTheMacDoes(_ example: Comparison) {
        let sides = ComparisonSpec(lines: ChartSpec.lines(of: example.code))?.sides
        #expect(sides?.map { [$0.label, $0.path, $0.description ?? ""] } == example.sides)
    }

    /// As `mobile_files.py` reads it, or the phone would ask for what the Mac doesn't know.
    @Test(arguments: cases)
    func namesTheFilesAsTheMacDoes(_ example: Case) {
        var seen: Set<String> = []
        let found = Self.files(MarkdownBlock.parse(example.markdown)).filter { seen.insert($0).inserted }
        #expect(found == example.files)
    }

    private func file(_ caption: String, _ path: String, isAlone: Bool = true) -> MarkdownBlock {
        .file(MediaReference(caption: caption, path: path, source: "![\(caption)](\(path))"), isAlone: isAlone)
    }

    @Test func aFileShowsWhereItWasWritten() {
        #expect(MarkdownBlock.parse("**Before**\n![a](/a.png)\n**After**\n![b](/b.png)\\") == [
            .text("**Before**"), file("a", "/a.png"), .text("**After**"), file("b", "/b.png"),
        ])
        // In a sentence it comes after the paragraph, and its caption stays.
        #expect(MarkdownBlock.parse("See ![the plan](/a.png) first.\nThen go.") == [
            .text("See ![the plan](/a.png) first.\nThen go."), file("the plan", "/a.png", isAlone: false),
        ])
        let item = MediaReference.split("Before ![old](/a.png)")
        #expect(item.text == "Before" && item.files.map(\.caption) == ["old"])
        #expect(MediaReference.split("See ![old](/a.png) here").text == "See ![old](/a.png) here")
    }

    @Test func aHalfWrittenLinkDoesNotShow() {
        let whole = "![The menu](</tmp/a b.png>)"
        for count in 2..<whole.count {
            #expect(MarkdownBlock.parse("So:\n" + whole.prefix(count), isStreaming: true) == [.text("So:")], "\(count)")
            #expect(MarkdownBlock.parse("- So: " + whole.prefix(count), isStreaming: true)
                == [.list([.init(depth: 0, marker: "•", text: "So: ")])], "\(count)")
        }
        #expect(MarkdownBlock.parse("So:\n" + whole, isStreaming: true).count == 2)
        for link in [
            "![the [new] one](/tmp/a.png)", #"![a \] b](/tmp/a.png)"#, #"![a](/tmp/a.png "The (old) title")"#,
            "![c](/tmp/d(1).png)", "![](file:///tmp/a%20b.png)",
        ] {
            #expect(MediaReference.all(in: link).count == 1 && MediaReference.withoutUnfinished(link) == link)
            for count in 2..<link.count {
                #expect(MediaReference.withoutUnfinished("a " + link.prefix(count)) == "a ", "\(link.prefix(count))")
            }
        }
        // What only starts like one is text.
        for text in ["Done!", "a [link](/tmp/x", "![x] and so on", "Finished ![x](/a.png) and"] {
            #expect(MarkdownBlock.parse(text, isStreaming: true).first == .text(text))
        }
        // Once it ended, whatever is there shows.
        #expect(MarkdownBlock.parse("![The me") == [.text("![The me")])
    }

    @Test func onlyWhatTheMacListsIsShown() throws {
        let reference = MediaReference(caption: "", path: "/a.png", source: "")
        let known = MediaFile(path: "/a.png", bytes: 3, stamp: "1")
        #expect(AnswerFiles([known], isStreaming: false).place(of: reference) == .file(known))
        #expect(AnswerFiles(nil, isStreaming: true).place(of: reference) == .expected)
        // Not looked at yet, on a slow disk.
        #expect(AnswerFiles([MediaFile(path: "/a.png", pending: true)], isStreaming: false).place(of: reference) == .expected)
        // From a pcode that can't send files.
        #expect(AnswerFiles(nil, isStreaming: false).place(of: reference) == nil)
        let spec = try #require(ComparisonSpec(lines: ["A: /a.png", "B: /b.png"]))
        #expect(AnswerFiles([known], isStreaming: false).place(of: spec) == nil)
        #expect(AnswerFiles([known, MediaFile(path: "/b.png")], isStreaming: false).place(of: spec) != nil)
    }

    @Test func aRowSaysWhatItsFilesAre() throws {
        let row = try JSONDecoder().decode(Row.self, from: Data("""
            {"id": "r1", "kind": "answer", "text": "", "media": [
                {"path": "/a%20b.png", "bytes": 9, "stamp": "1-9", "width": 4, "height": 3, "later": []},
                {"path": "/gone.html", "missing": "Gone.", "refused": true}]}
            """.utf8))
        let media = try #require(row.media)
        #expect(media[0].name == "a b.png" && media[0].kind == .image && media[0].width == 4)
        #expect(media[1].kind == .page && media[1].missing == "Gone." && media[1].refused == true)
        let done = try JSONDecoder().decode(ServerMessage.self, from: Data(
            #"{"type": "done", "tag": "t", "error": "", "data": "aGk=", "bytes": 7}"#.utf8))
        #expect(done == .done(tag: "t", error: "", session: nil, piece: .init(data: Data("hi".utf8), total: 7)))
    }

    @MainActor @Test func revealOnlyOverlaysMatchingScreenshots() {
        let first = MediaFile(path: "/a.png", width: 800, height: 400)
        var second = MediaFile(path: "/b.png", width: 800, height: 400)
        #expect(ComparisonBlock.canReveal([first, second], layout: nil))
        #expect(ComparisonBlock.canReveal([first, second], layout: .slider))
        #expect(!ComparisonBlock.canReveal([first, second], layout: .stacked))
        #expect(!ComparisonBlock.canReveal([first, second], layout: .sideBySide))
        #expect(ComparisonBlock.isPaired([first, second], layout: .sideBySide))
        #expect(!ComparisonBlock.canReveal([first, second, first], layout: nil))
        second.height = 401
        #expect(!ComparisonBlock.canReveal([first, second], layout: .slider))
        second.height = 400
        second.bytes = MediaStore.largestUnasked + 1
        #expect(!ComparisonBlock.canReveal([first, second], layout: nil))
        let clip = MediaFile(path: "/clip.mp4", width: 800, height: 400)
        #expect(!ComparisonBlock.canReveal([clip, clip], layout: nil))
    }

    @MainActor @Test func onlySmallKnownVideosLoadOnSight() {
        var clip = MediaFile(path: "/recording.mov")
        #expect(!MediaStore.previewsVideo(clip))
        clip.bytes = MediaStore.largestUnasked
        #expect(MediaStore.previewsVideo(clip))
        clip.bytes = MediaStore.largestUnasked + 1
        #expect(!MediaStore.previewsVideo(clip))
        #expect(!MediaStore.previewsVideo(MediaFile(path: "/a.pdf", bytes: 128)))
    }

    @Test func movieDurationRoundsUpWithoutShowingInvalidTimes() {
        #expect(Thumbnail.duration(0.1) == "0:01")
        #expect(Thumbnail.duration(59.2) == "1:00")
        #expect(Thumbnail.duration(3599.9) == "1:00:00")
        #expect(Thumbnail.duration(.nan) == nil)
        #expect(Thumbnail.duration(.infinity) == nil)
        #expect(Thumbnail.duration(0) == nil)
    }

    @Test func picturesHaveTheirPlaceBeforeTheyLoad() {
        func size(_ width: Int?, _ height: Int?) -> CGSize {
            MediaSize.fitted(MediaFile(path: "/a.png", width: width, height: height))
        }
        #expect(size(1200, 400) == CGSize(width: 1200, height: 400))
        #expect(size(1000, 2100) == CGSize(width: 200, height: 420))
        #expect(size(nil, nil) == MediaSize.unknown && size(0, 5) == MediaSize.unknown)
        let tall = MediaFile(path: "/a.png", width: 10, height: 20), wide = MediaFile(path: "/b.png", width: 20, height: 10)
        #expect(ComparisonBlock.isPaired([tall, tall], layout: nil))
        #expect(!ComparisonBlock.isPaired([tall, wide], layout: nil))
        #expect(!ComparisonBlock.isPaired([tall, tall], layout: .stacked))
        #expect(!ComparisonBlock.isPaired([tall, MediaFile(path: "/c.mp4")], layout: nil))
    }
}

/// Fetching them, with a Mac that is a function.
@MainActor struct MediaStoreTests {
    private let folder = URL.temporaryDirectory.appending(path: "media-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private let store: MediaStore
    private let file = MediaFile(path: "/tmp/a.png", bytes: 10, stamp: "1")

    init() {
        store = MediaStore(cache: MediaCache(folder: folder))
        store.machine = "mac"
    }

    private func settled(_ file: MediaFile) async throws -> MediaStore.State {
        for _ in 0..<500 {
            switch store.state(of: file) {
            case .ready, .failed: return store.state(of: file)
            default: try await Task.sleep(for: .milliseconds(10))
            }
        }
        return store.state(of: file)
    }

    private func contents(_ state: MediaStore.State) throws -> String {
        guard case .ready(let place) = state else { return "\(state)" }
        return String(decoding: try Data(contentsOf: place), as: UTF8.self)
    }

    @Test func aVideoHasAPictureOfItsOwnBeforeItIsHere() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let clip = MediaFile(path: "/tmp/a.mp4", bytes: 9_000_000, stamp: "1")
        var asked = 0
        store.fetchPoster = { _ in
            asked += 1
            return asked == 1 ? nil : Data("frame".utf8)
        }
        #expect(await store.poster(of: clip) == nil)
        // Not asked for again until the session is opened again.
        #expect(await store.poster(of: clip) == nil && asked == 1)
        store.leave()
        let place = try #require(await store.poster(of: clip))
        #expect(try Data(contentsOf: place) == Data("frame".utf8) && MediaKind(place) == .image)
        #expect(await store.poster(of: clip) == place && asked == 2)
        // The video is still to come.
        store.recall(clip)
        #expect(store.state(of: clip) == .waiting)
        // Another take of it has another picture.
        _ = await store.poster(of: MediaFile(path: "/tmp/a.mp4", bytes: 9_000_000, stamp: "2"))
        #expect(asked == 3)
    }

    @Test func piecesMakeTheFileAndItIsKept() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let whole = Array("0123456789".utf8)
        var asked: [Int] = []
        store.fetch = { _, offset in
            asked.append(offset)
            await Task.yield()
            return .data(Data(whole[offset..<min(offset + 4, whole.count)]), total: whole.count)
        }
        #expect(store.state(of: file) == .waiting)
        store.load(file)
        store.load(file)
        let state = try await settled(file)
        #expect(try contents(state) == "0123456789")
        // Each piece once, though it was asked for twice.
        #expect(asked == [0, 4, 8])
        if case .ready(let place) = state { #expect(place.lastPathComponent == "a.png") }

        // Cleared away while it was shown: it is fetched again, not opened where it was.
        if case .ready(let place) = state { try FileManager.default.removeItem(at: place) }
        store.recall(file)
        #expect(store.state(of: file) == .waiting)
        store.load(file)
        #expect(try contents(await settled(file)) == "0123456789")
        asked = [0, 4, 8]

        // On coming back it is still here, but not for another computer or once it changed.
        store.leave()
        #expect(store.state(of: file) == .waiting)
        store.recall(file)
        #expect(store.state(of: file) == state)
        store.leave()
        store.machine = "another"
        store.recall(file)
        #expect(store.state(of: file) == .waiting)
        store.machine = "mac"
        store.recall(MediaFile(path: file.path, stamp: "2"))
        #expect(store.state(of: MediaFile(path: file.path, stamp: "2")) == .waiting)
    }

    @Test func aLargerReplacementNeedsATap() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let clip = MediaFile(path: "/demo.mov", bytes: 100, stamp: "1")
        let larger = MediaFile(path: clip.path, bytes: MediaStore.largestUnasked + 1, stamp: "2")
        var requests: [MediaFile] = []
        store.fetch = { file, _ in
            requests.append(file)
            return file == clip ? .refused("Changed", now: larger) : .data(Data("new".utf8), total: 3)
        }
        store.load(clip, automatically: true)
        #expect(try await settled(clip) == .failed("This file grew beyond the preview limit."))
        #expect(requests == [clip])
        store.load(clip)
        #expect(try contents(await settled(clip)) == "new")
        #expect(requests == [clip, clip, larger])
    }

    @Test func aFileThatChangedStartsOver() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        store.fetch = { file, offset in
            if file.stamp == "1" {
                return offset == 0 ? .data(Data("old".utf8), total: 10)
                    : .refused("It changed.", now: MediaFile(path: file.path, bytes: 3, stamp: "2"))
            }
            return .data(Data("new".utf8), total: 3)
        }
        store.load(file)
        #expect(try contents(try await settled(file)) == "new")

        // One that never stops changing is given up on.
        let other = MediaFile(path: "/tmp/b.png", stamp: "1")
        store.fetch = { file, _ in .refused("It changed.", now: MediaFile(path: file.path, stamp: file.stamp! + "1")) }
        store.load(other)
        #expect(try await settled(other) == .failed("It changed."))
    }

    @Test func aMissingFileCanBeTriedAgain() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let gone = MediaFile(path: "/tmp/a.png", missing: "Gone.")
        #expect(store.state(of: gone) == .failed("Gone."))
        store.fetch = { _, _ in .refused("Still gone.") }
        store.load(gone)
        #expect(try await settled(gone) == .failed("Still gone."))
        store.fetch = { file, _ in
            file.stamp == nil ? .refused("It changed.", now: MediaFile(path: file.path, stamp: "3")) : .data(Data("back".utf8), total: 4)
        }
        store.load(gone)
        #expect(store.state(of: gone) == .loading(0))
        for _ in 0..<500 where store.state(of: gone) == .loading(0) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try contents(store.state(of: gone)) == "back")
    }

    @Test func leavingTheSessionStopsWhatIsComing() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var asked = 0
        store.fetch = { _, _ in
            asked += 1
            try? await Task.sleep(for: .milliseconds(20))
            return .data(Data("x".utf8), total: 1_000_000)
        }
        let other = MediaFile(path: "/tmp/b.mp4", stamp: "1")
        store.load(file)
        store.load(other)
        for _ in 0..<500 where asked < 4 { try await Task.sleep(for: .milliseconds(10)) }
        store.leave()
        let then = asked
        #expect(store.state(of: file) == .waiting && store.state(of: other) == .waiting)
        try await Task.sleep(for: .milliseconds(200))
        #expect(asked <= then + 1)
        // And it can come again.
        store.fetch = { _, _ in .data(Data("y".utf8), total: 1) }
        store.load(file)
        #expect(try contents(try await settled(file)) == "y")
    }

    /// Kept as a picture on white, or its dark lines would be lost behind pale boxes.
    @Test func aDrawingBecomesAPictureOnPaper() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        SVGRenderer.shared.secondsAllowed = 90
        defer { SVGRenderer.shared.secondsAllowed = 5 }
        let svg = Data("""
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 40 20"><rect width="12" height="20" fill="#ddf3ee"/>
            <path d="M12 10H40" stroke="#444"/></svg>
            """.utf8)
        store.fetch = { _, _ in .data(svg, total: svg.count) }
        let drawing = MediaFile(path: "/tmp/flow.svg", stamp: "1", width: 40, height: 20)
        store.load(drawing)
        for _ in 0..<9000 where store.state(of: drawing) == .loading(0) { try await Task.sleep(for: .milliseconds(10)) }
        guard case .ready(let place) = store.state(of: drawing) else { return #expect(Bool(false), "\(store.state(of: drawing))") }
        #expect(place.lastPathComponent == "flow.svg.png")
        let made = try #require(Thumbnail.decode(place, maxPixels: 400)).image
        #expect(made.width == 400 && made.height == 200)
        // Above the line, where nothing is drawn.
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(try #require(made.cropping(to: CGRect(x: 300, y: 20, width: 1, height: 1))), in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(pixel[0] > 250 && pixel[1] > 250 && pixel[2] > 250)
    }

    @Test func theOldestFilesMakeRoom() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = MediaCache(folder: folder, limit: 250)
        func keep(_ name: String) throws -> URL {
            let partial = try cache.partial()
            try Data(count: 100).write(to: partial)
            return try cache.keep(partial, as: MediaFile(path: "/tmp/\(name)", stamp: "1"), on: "mac")
        }
        let first = try keep("a.png"), second = try keep("b.png")
        for (place, age) in [(first, 300.0), (second, 200.0)] {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: place.deletingLastPathComponent().path)
        }
        // Looked at again, so the other one is older.
        #expect(cache.kept(MediaFile(path: "/tmp/a.png", stamp: "1"), on: "mac")?.path == first.path)
        let third = try keep("c.png")
        cache.prune()
        #expect([first, second, third].map { FileManager.default.fileExists(atPath: $0.path) } == [true, false, true])
    }

    @Test func aLargePictureIsDecodedSmall() throws {
        let place = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: place) }
        let context = try #require(CGContext(
            data: nil, width: 3000, height: 1500, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let picture = try #require(context.makeImage())
        let writer = try #require(CGImageDestinationCreateWithURL(place as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, picture, nil)
        #expect(CGImageDestinationFinalize(writer))
        let made = try #require(Thumbnail.decode(place, maxPixels: 600))
        #expect(made.image.width == 600 && made.image.height == 300)
        try Data("not a picture".utf8).write(to: place)
        #expect(Thumbnail.decode(place, maxPixels: 600) == nil)
    }
}
