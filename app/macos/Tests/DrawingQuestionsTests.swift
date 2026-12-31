import AppKit
import Foundation
import Testing
@testable import Pcode

/// Clicking a box in a drawing to ask about it.
@MainActor struct DrawingQuestionsTests {
    private static let flow = """
    <svg><title>Pairing</title>
    <group title="Clients" id="c"><row><box id="m">Mac</box><box id="i">iPhone | over Wi-Fi</box></row></group>
    <box id="r" color="accent">Relay | forwards only</box>
    <arrow from="i" to="r">dials out</arrow><arrow from="c" to="r" dash/></svg>
    """

    @Test func aBoxSaysWhatItIsAndWhatItTouches() throws {
        let drawing = try #require(Drawing.of(language: "svg", code: Self.flow))
        #expect(drawing.boxes.map(\.name) == ["Mac", "iPhone", "Relay"])
        #expect(drawing.boxes[1].quote(title: drawing.title, among: drawing.boxes) == """
        the box “iPhone” in the drawing “Pairing”
        over Wi-Fi
        Part of: Clients
        Links: iPhone → Relay: dials out; Clients → Relay
        """)
        // Without a title, its neighbours say which drawing.
        #expect(drawing.boxes[2].quote(title: nil, among: drawing.boxes).hasSuffix("Beside: Mac, iPhone"))
        // Arrows written as one share their label.
        let fan = try #require(Drawing.of(language: "svg", code: """
        <svg><row><box id="a">A</box><box id="b">B</box></row><box id="r">R</box><arrow from="a,b" to="r">asks</arrow><arrow from="r" to="r">again</arrow></svg>
        """))
        #expect(fan.boxes[1].links == ["B → R: asks"])
        let whole = CGRect(origin: .zero, size: drawing.size)
        #expect(drawing.boxes.allSatisfy { whole.contains($0.frame) })
    }

    @Test(arguments: ["", "---\ntitle: Pairing a phone with a Mac over the local network\n---\n"])
    func mermaidBoxesAreWhereTheyAreDrawn(_ title: String) async throws {
        let sequence = try #require(Drawing.of(language: "mermaid", code: title + """
        sequenceDiagram
          participant U as User
          participant M as Mac
          U->>M: Pair
          M-->>U: Show QR
        """))
        #expect(sequence.boxes.map(\.name) == ["User", "Mac"])
        #expect(sequence.boxes[0].kind == "participant" && sequence.boxes[0].links == ["User → Mac: Pair", "Mac → User: Show QR"])
        let schema = try #require(Drawing.of(language: "mermaid", code: title + """
        erDiagram
          ORDER ||--o{ ITEM : has
          ORDER {
            int id PK
          }
        """))
        #expect(schema.boxes.map(\.name) == ["ORDER", "ITEM"])
        #expect(schema.boxes[0].details == ["int id PK"] && schema.boxes[0].links == ["ORDER – ITEM: has"])

        // Something is drawn along each edge, and nothing just outside it.
        let colors = Dictionary(uniqueKeysWithValues: ThemedDrawing.colorNames.map { ($0, "#000000") })
        for drawing in [sequence, schema] {
            let bitmap = NSBitmapImageRep(cgImage: try #require(await drawing.picture(colors, scale: 2)))
            func ink(_ x: CGFloat, _ y: CGFloat) -> CGFloat { bitmap.colorAt(x: Int(x * 2), y: Int(y * 2))?.alphaComponent ?? 0 }
            for box in drawing.boxes {
                let edge = (-2...2).map { ink(box.frame.minX + CGFloat($0) / 2, box.frame.midY) }.max() ?? 0
                #expect(edge > 0.05, "\(box.name)")
                #expect(ink(box.frame.minX - 4, box.frame.minY + 6) == 0, "\(box.name)")
            }
        }
    }

    @Test func anSVGDrawnByHandHasNoBoxes() throws {
        let code = "<svg viewBox=\"0 0 300 100\"><rect width=\"90\" height=\"40\" fill=\"{{accent}}\"/></svg>"
        #expect(try #require(Drawing.of(language: "svg", code: code)).boxes.isEmpty)
    }

    // MARK: Clicking

    @MainActor private final class Fixture {
        let scroll = TranscriptScrollView(typography: .shared, theme: .make(background: .black, foreground: .white))
        let window: NSWindow
        var quotes: [ComposerQuote] = []
        var doc: TranscriptDocumentView { scroll.transcriptDocumentView }
        var drawing: DrawingView { get throws { try #require((doc.mountedRow(forItemID: "d") as? FigureRowView)?.drawing) } }

        init() async throws {
            scroll.frame = CGRect(x: 0, y: 0, width: 720, height: 700)
            window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = scroll
            scroll.layoutSubtreeIfNeeded()
            doc.onAskAbout = { [weak self] in self?.quotes.append($0) }
            doc.setItems([
                TranscriptItem(id: "q", payload: .prompt(label: "", text: "How do they pair?", isSide: false), turnID: "q"),
                TranscriptItem(id: "d", payload: .codeBlock(
                    language: "svg", code: DrawingQuestionsTests.flow, fullCopyCode: DrawingQuestionsTests.flow, showHeader: true, groupID: nil)),
                TranscriptItem(id: "a", payload: .prose(markdown: "After it", referenceDefinitions: "", copyMarkdown: nil)),
            ], pinToBottom: false)
            scroll.layoutSubtreeIfNeeded()
            for _ in 0..<200 where try drawing.image == nil { try await Task.sleep(for: .milliseconds(20)) }
            _ = try #require(try drawing.image)
        }

        func middle(_ name: String) throws -> CGPoint {
            let view = try drawing
            let frame = try #require(view.boxes.first { $0.name == name }.flatMap(view.frame(of:)))
            return doc.convert(CGPoint(x: frame.midX, y: frame.midY), from: view)
        }

        func send(_ type: NSEvent.EventType, _ point: CGPoint, clicks: Int = 1) throws {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: doc.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
            let target = try #require(doc.hitTest(doc.convert(point, to: doc.superview)))
            switch type {
            case .leftMouseDown: target.mouseDown(with: event)
            case .leftMouseDragged: target.mouseDragged(with: event)
            case .leftMouseUp: target.mouseUp(with: event)
            default: doc.mouseMoved(with: event)
            }
        }

        func click(_ point: CGPoint) async throws {
            try send(.leftMouseDown, point)
            try send(.leftMouseUp, point)
            await doc.questionClick?.value
        }
    }

    @Test func aClickQuotesTheBox() async throws {
        let fixture = try await Fixture()
        try await fixture.click(fixture.middle("Relay"))
        let quote = try #require(fixture.quotes.first)
        #expect(fixture.quotes.count == 1)
        #expect(quote.text.hasPrefix("the box “Relay” in the drawing “Pairing”\nforwards only"))
        #expect(quote.origin == .reply && quote.turnPrompt == "How do they pair?")
    }

    @Test func otherPressesQuoteNothing() async throws {
        let fixture = try await Fixture()
        // Beside every box.
        let view = try fixture.drawing
        try await fixture.click(fixture.doc.convert(CGPoint(x: 2, y: 2), from: view))
        // A drag selects, from the box to the text below.
        try fixture.send(.leftMouseDown, fixture.middle("Mac"))
        let below = try #require(fixture.doc.mountedRow(forItemID: "a")).frame
        try fixture.send(.leftMouseDragged, CGPoint(x: below.minX + 40, y: below.midY))
        try fixture.send(.leftMouseUp, CGPoint(x: below.minX + 40, y: below.midY))
        await fixture.doc.questionClick?.value
        #expect(fixture.doc.selectedPlainText().contains("After"))
        // The click that puts the selection away.
        try await fixture.click(fixture.middle("Mac"))
        #expect(fixture.doc.selectedPlainText().isEmpty && fixture.quotes.isEmpty)
        // Nowhere to put a quote.
        fixture.doc.onAskAbout = nil
        view.ask = nil
        #expect(try fixture.doc.drawingBox(at: fixture.doc.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), from: view)) == nil)
    }

    /// The second press of a double-click enlarges; it must take the first one's question back.
    @Test func aDoubleClickOnlyEnlarges() async throws {
        let fixture = try await Fixture()
        let point = try fixture.middle("Relay")
        try fixture.send(.leftMouseDown, point)
        try fixture.send(.leftMouseUp, point)
        let asked = try #require(fixture.doc.questionClick)
        try fixture.send(.leftMouseDown, point, clicks: 2)
        #expect(asked.isCancelled)
        await asked.value
        // The window sends the release where the press went.
        try fixture.drawing.mouseUp(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: fixture.doc.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: fixture.window.windowNumber, context: nil, eventNumber: 0, clickCount: 2, pressure: 1)))
        await fixture.doc.questionClick?.value
        #expect(fixture.quotes.isEmpty)
        _ = WorkspacePreview.dismissActive(in: fixture.window)
    }

    @Test func pointingMarksTheBoxAndVoiceOverCanAsk() async throws {
        let fixture = try await Fixture()
        try fixture.send(.mouseMoved, fixture.middle("iPhone"))
        #expect(try fixture.drawing.hoveredBox?.name == "iPhone")
        #expect(try fixture.drawing.toolTip?.contains("iPhone") == true)
        fixture.doc.clearRowHover()
        #expect(try fixture.drawing.hoveredBox == nil)

        let actions = fixture.doc.rowAccessibilityActions(at: 1)
        #expect(actions.map(\.name).contains("Open large view"))
        let ask = try #require(actions.first { $0.name == "Add “Relay” to message" })
        #expect(ask.handler?() == true)
        #expect(fixture.quotes.first?.text.contains("Relay") == true)
    }
}
