import CoreGraphics
import Foundation
import Testing
#if os(iOS)
@testable import PcodeMobile
#else
@testable import Pcode
#endif

/// `mermaid` blocks, laid out by MermaidKit and painted by the apps.
struct MermaidDrawingTests {
    static let kinds = [
        "flowchart LR\n subgraph s[Host]\n a[Loop] --> b{Tool?}\n end\n u((User)) -->|asks| a\n b -->|yes| c[(Disk)]",
        "sequenceDiagram\n autonumber\n actor U as User\n participant M as Mac\n U->>M: Pair\n M-->>U: Show QR\n alt Confirmed\n U->>M: Yes\n end",
        "stateDiagram-v2\n [*] --> Idle\n Idle --> Running : prompt\n Running --> [*]",
        "classDiagram\n class A {\n +String name\n }\n A <|-- B : is",
        "erDiagram\n A ||--o{ B : has\n A {\n int id PK\n }",
        "gitGraph\n commit id: \"a\"\n branch dev\n commit id: \"b\"",
        "mindmap\n root((Pcode))\n  Mac\n  iPhone",
    ]
    private static let colors = Dictionary(uniqueKeysWithValues: ThemedDrawing.colorNames.map { ($0, "#808080") })
        .merging(["card": "#000000", "text": "#ffffff"]) { $1 }

    @Test(arguments: kinds) @MainActor func isDrawn(_ code: String) async throws {
        let drawing = try #require(Drawing.of(language: "Mermaid", code: code))
        #expect(drawing.size.width > 40 && drawing.size.height > 40 && !drawing.words.isEmpty)
        #expect(drawing.text([:]) == code)
        let image = try #require(await drawing.picture(Self.colors, scale: 2, isBacked: true))
        #expect(abs(CGFloat(image.width) - drawing.size.width * 2) <= 2)
        // Something on the black card.
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try #require(CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        #expect(pixels.contains { $0 > 90 && $0 < 255 } && pixels[3] == 255 && pixels[0] == 0)
    }

    private static func lines(_ header: String, _ count: Int, _ line: (Int) -> String) -> String {
        header + "\n" + (0..<count).map(line).joined(separator: "\n")
    }

    private static let undrawable: [String] = {
        var codes = ["", "flowchart TD", "floochart TD\n A --> B", "flowchart TD\n A[Start --> B{Broken\n B -->|yes C[x]"]
        // Part of it would be left out.
        codes.append("flowchart TD\n A[One] --> B[Two]\n this line is not mermaid ???\n B --> C")
        codes.append("flowchart TD\n A" + String(repeating: "[", count: 15_000))
        codes.append("flowchart TD\n A[\"" + String(repeating: "x", count: 19_000) + "\"] --> B")
        for count in [60, 200] { codes.append(lines("flowchart TD", count) { " n\($0) --> n\($0 + 1)" }) }
        let nested = lines("flowchart TD", 300) { "subgraph s\($0)" }
        codes.append(nested + "\nA --> B\n" + String(repeating: "end\n", count: 300))
        codes.append(lines("mindmap\n root((x))", 900) { "  leaf \($0)" })
        codes.append(lines("gantt\n section A", 600) { " t\($0) :a\($0), 2026-01-01, 3d" })
        return codes
    }()

    @Test(arguments: undrawable)
    func whatCannotBeDrawnWholeAndLegibleStaysCode(_ code: String) {
        let started = Date()
        #expect(MermaidDrawing(code) == nil)
        #expect(Date().timeIntervalSince(started) < 2)
    }

    @Test func aWideFlowchartIsTurned() throws {
        let boxes = (0..<8).map { "n\($0)[Step number \($0) of the build]" }.joined(separator: " --> ")
        let drawing = try #require(MermaidDrawing("flowchart LR\n " + boxes))
        #expect(drawing.size.width < 400 && drawing.size.height > 400)
    }

    @Test func voiceOverReadsTitleAndSteps() throws {
        let drawing = try #require(MermaidDrawing("---\ntitle: Pairing\n---\nsequenceDiagram\n A->>B: Scan the code"))
        #expect(drawing.title == "Pairing" && drawing.words.contains("Scan the code"))
    }
}
