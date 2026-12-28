import AppKit
import Testing
@testable import Pcode

/// `svg` blocks in the transcript, drawn in its colours.
@MainActor struct DrawingRowTests {
    private let svg = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 300"><title>Relay</title>
    <text x="20" y="40" fill="{{text}}">Mac to phone</text><path d="M100 100H400" stroke="{{line}}"/></svg>
    """

    private func theme(_ background: NSColor, _ foreground: NSColor) -> TranscriptTheme {
        .make(background: background, foreground: foreground)
    }

    private func doc() -> (TranscriptScrollView, TranscriptDocumentView) {
        let scroll = TranscriptScrollView(typography: .shared, theme: theme(.black, .white))
        scroll.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
        scroll.layoutSubtreeIfNeeded()
        return (scroll, scroll.transcriptDocumentView)
    }

    @Test func itsHeightIsKnownBeforeItIsDrawn() async throws {
        let (scroll, doc) = doc()
        defer { withExtendedLifetime(scroll) {} }
        let item = TranscriptItem(id: "d", payload: .codeBlock(
            language: "svg", code: svg, fullCopyCode: svg, showHeader: true, groupID: nil))
        let after = TranscriptItem(id: "p", payload: .prose(markdown: "After.", referenceDefinitions: "", copyMarkdown: nil))
        doc.setItems([item, after], pinToBottom: true)
        let row = try #require(doc.mountedRow(forItemID: "d") as? FigureRowView)
        let view = try #require(row.drawing)
        let top = doc.layoutEngine.entries[1].yOffset
        #expect(row.frame.height == 300 + FigureRowView.padding.height * 2 && view.image == nil)
        for _ in 0..<800 where view.image == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(view.image?.width == 1280)
        #expect(doc.layoutEngine.entries[1].yOffset == top)
        #expect(doc.accessibilityMetadata(for: item).label == "Relay. Mac to phone")
        #expect(TranscriptMark.marks(in: doc.items).map(\.text) == ["Relay"])
        #expect(doc.rowAccessibilityActions(at: 0).map(\.name).contains("Enlarge drawing"))
    }

    @Test func everyColourNameIsFilledInForLightAndDark() {
        let dark = ThemedDrawing.colors(theme(.black, .white)), light = ThemedDrawing.colors(theme(.white, .black))
        #expect(Set(dark.keys) == ThemedDrawing.colorNames && Set(light.keys) == ThemedDrawing.colorNames)
        #expect(dark["text"] != light["text"] && dark["accent"] != light["accent"])
        #expect((Array(dark.values) + light.values).allSatisfy { $0.wholeMatch(of: /#[0-9a-f]{6}/) != nil })
    }

    @Test func aDrawingBeingWrittenHoldsItsPlaceAndOnlyGrows() throws {
        let (scroll, doc) = doc()
        defer { withExtendedLifetime(scroll) {} }
        doc.reveals.paceMode = .typed
        doc.appendStreamingDelta("Here it is.\n\n```svg\n<svg viewBox=\"0 0")
        #expect(doc.items.count == 1)
        doc.appendStreamingDelta(" 640 300\">\n<text")
        let id = try #require(doc.items.last?.id)
        #expect(doc.items.count == 2 && doc.items.last?.figure == .pending)
        let row = try #require(doc.mountedRow(forItemID: id))
        let (top, height) = (row.frame.minY, row.frame.height)
        #expect(height == PendingDrawingView.height)
        doc.appendStreamingDelta(" fill=\"{{text}}\">Hi</text>\n</svg>\n")
        #expect(doc.items.last?.figure == .pending)
        doc.appendStreamingDelta("```\n\nAfter.\n\n")
        let settled = try #require(doc.items.first { $0.id == id })
        guard case .drawing? = settled.figure else { return #expect(Bool(false), "not drawn") }
        let drawn = try #require(doc.mountedRow(forItemID: id))
        #expect(drawn.frame.minY == top && drawn.frame.height == 300 + FigureRowView.padding.height * 2)
        doc.finishStreamingTurn(status: .complete)
        #expect(doc.items.filter { $0.figure == .pending }.isEmpty && doc.items.count >= 3)
    }

    @Test func oneCutOffShowsItsSource() {
        let (scroll, doc) = doc()
        defer { withExtendedLifetime(scroll) {} }
        doc.reveals.paceMode = .typed
        doc.appendStreamingDelta("```svg\n<svg viewBox=\"0 0 640 300\">\n<text")
        doc.finishStreamingTurn(status: .cancelled)
        #expect(doc.items.allSatisfy { $0.figure == nil })
        #expect(doc.items.contains { if case .codeBlock("svg"?, let code, _, _, _, _) = $0.payload { code.hasPrefix("<svg") } else { false } })
    }

    /// Cut short, Mermaid still parses: without the rest it would look finished.
    @Test(arguments: ["", "- Flow:\n\n  "]) func mermaidCutOffShowsItsSource(_ before: String) {
        let (scroll, doc) = doc()
        defer { withExtendedLifetime(scroll) {} }
        doc.reveals.paceMode = .typed
        let indent = before.isEmpty ? "" : "  "
        let code = "\(before)```mermaid\n\(indent)sequenceDiagram\n\(indent)A->>B: one\n\(indent)B->>A: two\n"
        doc.appendStreamingDelta(code)
        if before.isEmpty { #expect(doc.items.last?.figure == .pending) }
        doc.finishStreamingTurn(status: .cancelled)
        #expect(doc.items.allSatisfy { $0.figure == nil })
        #expect(TranscriptMarkdown.parseBlocks(code + indent + "```").contains {
            if case .codeBlock("mermaid"?, _, _, _, _, _) = $0 { true } else { false }
        })
    }

    @Test func anSVGFileKeepsItsArrowheads() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).svg")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 200"><marker id="a" markerWidth="60" markerHeight="60" refX="30" refY="30" \
        markerUnits="userSpaceOnUse"><rect width="60" height="60" fill="#ff0000"/></marker>\
        <path d="M100 100H300" stroke="black" marker-end="url(#a)"/></svg>
        """.utf8).write(to: file)
        let still = try #require(await Task.detached { MarkdownImage.thumbnail(file, maxPixels: 800) }.value)
        let bitmap = NSBitmapImageRep(cgImage: still)
        #expect(still.width == 800)
        #expect(try #require(bitmap.colorAt(x: 600, y: 160)).redComponent > 0.8)
    }
}
