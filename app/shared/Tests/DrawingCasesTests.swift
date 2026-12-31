import CoreGraphics
import Foundation
import Testing
#if os(iOS)
@testable import PcodeMobile
#else
@testable import Pcode
#endif

/// `tests/data/drawing_cases.json`, which the terminal's parser (`drawing_block.py`) is
/// tested against too. Both apps run this file.
struct DrawingCasesTests {
    struct Block: Decodable, Sendable, CustomTestStringConvertible {
        struct Expected: Decodable, Sendable {
            let title: String?
            let words: [String]
            /// Not given for layout tags, whose size depends on the font.
            let width, height: CGFloat?
        }

        let name, code: String
        let drawing: Expected?
        var testDescription: String { name }
    }

    struct Fence: Decodable, Sendable, CustomTestStringConvertible {
        let name, source: String
        let recover: Bool
        var testDescription: String { name }
    }

    private struct Fixture: Decodable { let blocks: [Block], fences: [Fence] }
    private final class Anchor {}

    private static let fixture: Fixture = {
        guard let url = Bundle(for: Anchor.self).url(forResource: "drawing_cases", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return Fixture(blocks: [], fences: []) }
        return (try? JSONDecoder().decode(Fixture.self, from: data)) ?? Fixture(blocks: [], fences: [])
    }()

    static let blocks = fixture.blocks
    static let fences = fixture.fences

    @Test(arguments: fences) func missingFence(_ test: Fence) {
        let lines = test.source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        #expect((Drawing.missingFence(in: lines, opening: 0) != nil) == test.recover)
        let settler = MarkdownSettler()
        for character in test.source { _ = settler.append(String(character)) }
        _ = settler.finish()
        #expect(settler.lastParsedBlocks == TranscriptMarkdown.parseBlocks(test.source))
        if test.recover {
            #expect(settler.lastParsedBlocks.count >= 2)
        }
    }

    private static let colors = Dictionary(uniqueKeysWithValues: ThemedDrawing.colorNames.map { ($0, "#ff0000") })

    @Test func theFixtureLoads() { #expect(Self.blocks.count > 10) }

    @Test(arguments: blocks) func readsABlock(_ block: Block) {
        let drawing = ThemedDrawing(block.code)
        #expect((drawing == nil) == (block.drawing == nil))
        guard let drawing, let expected = block.drawing else { return }
        #expect(drawing.title == expected.title && drawing.words == expected.words.joined(separator: ". "))
        if let width = expected.width, let height = expected.height { #expect(drawing.size == CGSize(width: width, height: height)) }
        #expect(!drawing.filled(Self.colors).contains("{{"))
        // One in its own colours was made for no background of ours: white, wherever it is.
        let isItsOwn = block.name.hasPrefix("its own colours"), paper = isItsOwn ? "#ffffff" : "#ff0000"
        #expect(drawing.filled(Self.colors, isBacked: true).contains("fill=\"\(paper)\"/>"))
        #expect(!isItsOwn || drawing.filled(Self.colors).contains("fill=\"#ffffff\"/>"))
    }

    /// The red, green, blue and alpha of a pixel, from 0 to 255.
    private static func pixel(_ image: CGImage, _ x: CGFloat, _ y: CGFloat) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let size = CGSize(width: image.width, height: image.height)
        context.draw(image, in: CGRect(x: -x * size.width, y: -(1 - y) * size.height, width: size.width, height: size.height))
        return bytes
    }

    /// For tests of the drawing, not of the time limit: WebKit can take a while to start on a
    /// simulator that has only just booted.
    @MainActor static func patientRenderer() -> SVGRenderer {
        let renderer = SVGRenderer()
        renderer.secondsAllowed = 90
        return renderer
    }

    @MainActor @Test func webKitDrawsArrowheadsOnNothing() async throws {
        let svg = """
        <?xml version="1.0" encoding="UTF-8"?>
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 200"><marker id="a" viewBox="0 0 10 10" refX="5" refY="5" \
        markerWidth="60" markerHeight="60" orient="auto" markerUnits="userSpaceOnUse"><path d="M0 0H10V10H0z" fill="#ff0000"/></marker>
        <path d="M100 100H300" stroke="#0000ff" stroke-width="4" marker-end="url(#a)"/></svg>
        """
        let image = try #require(await Self.patientRenderer().draw(Data(svg.utf8), pixels: CGSize(width: 800, height: 400)))
        #expect(image.width == 800 && image.height == 400)
        // Off the line, where only the arrowhead reaches.
        let head = Self.pixel(image, 0.75, 0.4)
        #expect(head[0] > 200 && head[2] < 80 && head[3] == 255, "\(head)")
        #expect(Self.pixel(image, 0.02, 0.05)[3] == 0)
    }

    @MainActor @Test func oneItCannotDrawDoesNotHoldUpTheNext() async {
        let good = Data("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 20 20'><rect width='20' height='20'/></svg>".utf8)
        let renderer = Self.patientRenderer()
        async let empty = renderer.draw(good, pixels: .zero)
        async let first = renderer.draw(good, pixels: CGSize(width: 40, height: 40))
        async let second = renderer.draw(good, pixels: CGSize(width: 60, height: 60))
        let sizes = await [empty?.width, first?.width, second?.width]
        #expect(sizes == [nil, 40, 60])
    }

    /// Ten copies of ten copies, twelve deep.
    private static let hostile: String = {
        let uses = (1...12).map { level in
            "<g id='g\(level)'>" + String(repeating: "<use href='#g\(level - 1)'/>", count: 10) + "</g>"
        }.joined()
        return "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 20 20'><defs><g id='g0'><rect width='9' height='9' "
            + "fill='{{text}}'/></g>\(uses)</defs><use href='#g12'/></svg>"
    }()

    @Test func oneThatCopiesItselfOverAndOverIsRefused() {
        #expect(ThemedDrawing(Self.hostile) == nil)
        #expect(!SVGWeight.isBearable(Data(Self.hostile.utf8)))
        #expect(ThemedDrawing(Self.hostile.replacingOccurrences(of: "#g12", with: "#g2")) != nil)
        let filled = Self.hostile.replacingOccurrences(of: "<use href='#g12'/></svg>", with: "<defs><pattern id='p'><use href='#g12'/></pattern></defs></svg>")
        #expect(ThemedDrawing(filled) == nil)
        // WebKit draws the first of two with one name, whichever of them is the heavy one.
        let twice = Self.hostile.replacingOccurrences(of: "</svg>", with: (0...12).map { "<g id='g\($0)'/>" }.joined() + "</svg>")
        #expect(!SVGWeight.isBearable(Data(twice.utf8)))
        // One in a circle draws nothing twice.
        #expect(SVGWeight.isBearable(Data("<svg><g id='a'><use href='#b'/></g><g id='b'><use href='#a'/></g></svg>".utf8)))
        let chain = (1...5000).map { "<g id='c\($0)'><use href='#c\($0 - 1)'/></g>" }.joined()
        #expect(!SVGWeight.isBearable(Data("<svg>\(chain)<use href='#c5000'/></svg>".utf8)))
    }

    @MainActor @Test func aSlowOneIsGivenUpOn() async {
        let good = Data("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 20 20'><rect width='20' height='20'/></svg>".utf8)
        let renderer = Self.patientRenderer(), size = CGSize(width: 40, height: 40)
        #expect(await renderer.draw(good, pixels: size) != nil)
        renderer.secondsAllowed = 1.5
        let started = Date(), slow = Self.hostile.replacingOccurrences(of: "#g12", with: "#g8")
        #expect(await renderer.draw(Data(slow.utf8), pixels: size) == nil)
        #expect(Date().timeIntervalSince(started) < 30)
        renderer.secondsAllowed = 90
        #expect(await renderer.draw(good, pixels: size) != nil)
    }

    @MainActor @Test func oneWebKitCannotReadIsAFailureNotABlank() async {
        let broken = Data("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 20 20'><use xlink:href='#a'/></svg>".utf8)
        #expect(await SVGRenderer.shared.draw(broken, pixels: CGSize(width: 40, height: 40)) == nil)
    }
}
