import AppKit
import Foundation
import Testing
@testable import Pcode

/// The paper an SVG file gets, so its lines can be seen in a dark window and in a light one.
@MainActor struct InkLightnessTests {
    struct Sketch: CustomTestStringConvertible {
        let testDescription: String
        let svg: String
        /// A place on one of its lines, in its own 600 × 200 space.
        var line = CGPoint(x: 300, y: 60)
    }

    /// Three boxes in a row with an arrow between each two, a loop under them and a label.
    nonisolated private static func boxes(fill: String, words: String, lines: String) -> String {
        let boxes = [20, 230, 440].map {
            "<rect x='\($0)' y='20' width='140' height='80' rx='8' fill='\(fill)'/>"
                + "<text x='\($0 + 70)' y='66' text-anchor='middle' font-size='16' fill='\(words)'>Service</text>"
        }.joined()
        return """
        <svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 600 200' font-family='Helvetica'>\(boxes)
        <g stroke='\(lines)' stroke-width='2' fill='none'><path d='M160 60H222'/><path d='M370 60H432'/>
        <path d='M510 100V150H90V108'/></g>
        <g fill='\(lines)'><path d='M230 60l-10 -5v10z'/><path d='M440 60l-10 -5v10z'/><path d='M90 100l-5 10h10z'/>
        <text x='300' y='175' text-anchor='middle' font-size='14'>retries</text></g></svg>
        """
    }

    nonisolated private static let sketches = [
        Sketch(testDescription: "pale boxes, dark arrows",
               svg: boxes(fill: "#e0e7ff", words: "#1e1b4b", lines: "#1f2937"), line: CGPoint(x: 190, y: 60)),
        Sketch(testDescription: "dark boxes, light arrows",
               svg: boxes(fill: "#1e293b", words: "#f8fafc", lines: "#e2e8f0"), line: CGPoint(x: 190, y: 60)),
        Sketch(testDescription: "light lines on nothing",
               svg: "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 600 200'><path d='M10 60H590M10 140H590' stroke='white' stroke-width='3'/></svg>"),
        Sketch(testDescription: "dark lines on nothing",
               svg: "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 600 200'><path d='M10 60H590M10 140H590' stroke='black' stroke-width='3'/></svg>"),
        Sketch(testDescription: "one dark shape",
               svg: "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 600 200'><circle cx='300' cy='100' r='80' fill='#111'/></svg>"),
        Sketch(testDescription: "one light shape",
               svg: "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 600 200'><circle cx='300' cy='100' r='80' fill='#fafafa'/></svg>"),
    ]

    private static func luminance(_ color: NSColor) -> CGFloat {
        let color = color.usingColorSpace(.sRGB)!
        func linear(_ part: CGFloat) -> CGFloat { part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
    }

    private static func contrast(_ one: NSColor, _ other: NSColor) -> CGFloat {
        let both = [luminance(one), luminance(other)].sorted()
        return (both[1] + 0.05) / (both[0] + 0.05)
    }

    /// The large view is over a dark scrim, whatever the window is.
    @Test(arguments: sketches, [true, false]) func linesCanBeSeen(_ sketch: Sketch, isDark: Bool) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ink-\(UUID().uuidString).svg")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(sketch.svg.utf8).write(to: file)
        let still = try #require(MarkdownImage.thumbnail(file))
        let bitmap = NSBitmapImageRep(cgImage: still), scale = CGFloat(still.width) / 600
        let line = try #require(bitmap.colorAt(x: Int(sketch.line.x * scale), y: Int(sketch.line.y * scale)))
        #expect(line.alphaComponent > 0.99)
        let window = NSColor(white: isDark ? 0.12 : 1, alpha: 1)
        let paper = MarkdownImageButton.backing(inkLightness: still.inkLightness, isDark: isDark) ?? window
        #expect(Self.contrast(line, paper) > 4.5)
    }
}
