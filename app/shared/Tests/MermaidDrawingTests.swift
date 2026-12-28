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
        "sequenceDiagram\n autonumber\n actor U as User\n participant M as Mac\n U->>M: Pair\n M-->>U: Show QR\n alt Confirmed\n U->>M: Yes\n end",
        "sequenceDiagram\n participant S as Server (gunicorn)\n S->>S: a --> b, then --x\n Note over S: Done",
        "sequenceDiagram\r\n box Backend\r\n participant A\r\n end\r\n loop\tEvery minute\r\n A->>B: poll\r\n end",
        "erDiagram\n A ||--o{ B : has\n A {\n int id PK\n }",
        "erDiagram\n A {\n decimal(10,2)\tprice UK \"in cents\"\n }",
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

    /// MermaidKit draws each of these as if it were whole.
    private static let partlyRead = [
        "sequenceDiagram\n autonumber 9223372036854775807\n A->>B: x",
        "sequenceDiagram\n autonumber 0\n A->>B: x",
        "sequenceDiagram\n A->>B: one; B->>A: two",
        "sequenceDiagram\n loop forever\n A->>B: x",
        "sequenceDiagram\n box rgb(33, 66, 99) Backend\n participant A\n end\n A->>B: x",
        "sequenceDiagram\n box Blue Front\n participant A\n end\n A->>B: x",
        "sequenceDiagram\n A->>B: x\n loop retry\n Note left of A: waits\n A->>B: y\n end",
        "sequenceDiagram\n A->>B: x\n links A: {}",
        "erDiagram\n HOUSE ||--|| STREET : on\n HOUSE only one to zero or more ROOM : contains",
        "erDiagram\n A ||--o{ B : sends\n B }|--o| A : receives",
        "erDiagram\n EMP ||--o{ EMP : manages",
        "erDiagram\n A {\n int id \"one<br>two\"\n }",
        "sequenceDiagram\n A->>B: say #quot;hi#quot;",
        "erDiagram\n p[Person] {\n int id\n }",
    ]

    /// `LayoutTags` draws these better.
    private static let otherKinds = [
        "flowchart TD\n A --> B", "graph LR\n A --> B", "stateDiagram-v2\n A --> B", "classDiagram\n A <|-- B", "gitGraph\n commit",
        "pie\n \"Dogs\" : 4", "gantt\n section A\n Task :a1, 2026-01-01, 30d", "mindmap\n root((x))",
    ]

    private static let undrawable = ["", "sequenceDiagram", "sequenceDiagramm\n A->>B: x"] + partlyRead + otherKinds + [
        lines("sequenceDiagram", 300) { " A->>B: message \($0)" },
        lines("sequenceDiagram", 60) { " P\($0)->>P\($0 + 1): x" },
        lines("sequenceDiagram", 32) { _ in " A->>B: ;" + String(repeating: " ", count: 290) + String(repeating: "a ", count: 145) } + "?\n bad",
        lines("erDiagram", 200) { " E\($0) ||--o{ E\($0 + 1) : has" },
        "sequenceDiagram\n A->>B: " + String(repeating: "x", count: 19_000),
    ]

    @Test(arguments: undrawable)
    func whatCannotBeDrawnWholeAndLegibleStaysCode(_ code: String) {
        let started = Date()
        #expect(MermaidDrawing(code) == nil)
        #expect(Date().timeIntervalSince(started) < 2)
    }

    @Test func longMessagesWrapInsteadOfSpreadingTheColumns() throws {
        let long = (0..<4).map { " P\($0)->>P\($0 + 1): \(String(repeating: "several words ", count: 8))" }.joined(separator: "\n")
        #expect(try #require(MermaidDrawing("sequenceDiagram\n" + long)).size.width < 1100)
    }

    @Test func voiceOverReadsTitleAndSteps() throws {
        let drawing = try #require(MermaidDrawing("---\ntitle: Pairing\n---\nsequenceDiagram\n A->>B: Scan the code"))
        #expect(drawing.title == "Pairing" && drawing.words.contains("Scan the code"))
        // It is in the picture too.
        #expect(try drawing.size.height > #require(MermaidDrawing("sequenceDiagram\n A->>B: Scan the code")).size.height)
    }
}
