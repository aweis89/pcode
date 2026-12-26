import AppKit
import Testing
@testable import Pcode

/// `chart` and `compare` blocks, drawn in an answer over the text they stay underneath.
@MainActor struct TranscriptFigureTests {
    private let chart = "bar | p95 latency | ms\nroute, before, after\n\"checkout, v2\", 220, 134\nsearch, , 188"

    private func figure(_ language: String?, _ code: String) -> TranscriptFigure? { .of(language: language, code: code) }

    @Test func readsAChartAndItsData() throws {
        guard case .chart(let spec)? = figure("chart", chart) else { return #expect(Bool(false), "not a chart") }
        #expect(spec.shape == .bar && spec.title == "p95 latency" && spec.unit == "ms" && spec.axis == "route")
        #expect(spec.labels == ["checkout, v2", "search"])
        #expect(spec.series.map(\.name) == ["before", "after"])
        #expect(spec.series[0].values == [220, nil])
        #expect(spec.csv == "route,before,after\n\"checkout, v2\",220,134\nsearch,,188")
        #expect(spec.spoken(220) == "220 ms")
    }

    @Test func whatIsNotOneStaysCode() {
        #expect(figure("swift", chart) == nil)
        #expect(figure("chart", "bar | t | ms\nroute, p95\ncheckout, fast") == nil)
        #expect(figure("chart", "pie | t\na, b\nc, 1") == nil)
        #expect(figure("chart", "bar\na, b\nc, 1\nc, 2") == nil)
        #expect(figure("compare", "Before: a.png\nAfter: /b.png") == nil)
        #expect(figure("compare", "Before: /a.sh\nAfter: /b.sh") == nil)
        // Being written, it holds a place instead of flashing its source.
        #expect(figure("chart", "bar | t | ms\nroute, p95") == .started(isChart: true))
        #expect(figure("compare", "Before: /a.png") == .started(isChart: false))
    }

    @Test func aTableOfNumbersCanBeCharted() throws {
        func table(_ headers: [String], _ rows: [[String]]) -> MarkdownTable {
            func cells(_ row: [String]) -> [MarkdownTableCell] { row.map { .init(markdown: $0, plainText: $0) } }
            return MarkdownTable(
                headers: cells(headers), alignments: headers.map { _ in .natural }, rows: rows.map(cells))
        }
        let latency = try #require(ChartSpec(table: table(
            ["Route", "Before", "After", "Owner"],
            [["a", "1,220 ms", "134 ms", "web"], ["b", "310 ms", "188 ms", "api"]])))
        #expect(latency.unit == "ms" && latency.shape == .bar)
        #expect(latency.series.map(\.name) == ["Before", "After"])
        #expect(latency.series[0].values == [1220, 310])
        #expect(ChartSpec(table: table(["Name", "Role"], [["a", "web"], ["b", "api"]])) == nil)
    }

    private func transcript(_ blocks: [TranscriptItem]) -> (TranscriptScrollView, TranscriptDocumentView) {
        let scroll = TranscriptScrollView(typography: .shared, theme: .make(background: .black, foreground: .white))
        scroll.frame = CGRect(x: 0, y: 0, width: 720, height: 900)
        scroll.layoutSubtreeIfNeeded()
        scroll.transcriptDocumentView.setItems(blocks, pinToBottom: true)
        return (scroll, scroll.transcriptDocumentView)
    }

    private func block(_ id: String, _ language: String, _ code: String) -> TranscriptItem {
        TranscriptItem(id: id, payload: .codeBlock(
            language: language, code: code, fullCopyCode: code, showHeader: true, groupID: nil))
    }

    @Test func aFigureIsPartOfTheAnswer() throws {
        let item = block("turn-1-md-2-3", "chart", chart)
        #expect(item.kind == .figure)
        #expect(Narration.messageID(for: item) == "turn-1-md-2")
        #expect(FindScope.conversation.covers(item))
    }

    @Test func aChartKeepsItsHeightAndItsSource() throws {
        let (scroll, doc) = transcript([
            block("a-1", "chart", chart), block("a-2", "chart", "bar | t | ms\nroute, p95"),
            block("a-3", "compare", "Before: /gone/a.png\nAfter: /gone/b.png"),
        ])
        defer { withExtendedLifetime(scroll) {} }
        #expect(doc.layoutEngine.entries.map(\.height)
            == [ChartFigure.height, ChartFigure.height, ComparisonView.fitted([nil, nil], width: 700).height])
        #expect(doc.mountedRow(forItemID: "a-1") is FigureRowView)
        #expect(doc.plainTextForCopy(at: 0) == chart)
    }

    @Test func marksWhatIsWorthFinding() {
        let items = [
            TranscriptItem(id: "p", payload: .prompt(label: "", text: "Why?\nReally", isSide: false)),
            block("c", "chart", chart),
            TranscriptItem(id: "e", payload: .note(text: "It broke", tone: .error)),
            TranscriptItem(id: "t", payload: .prose(markdown: "Text", referenceDefinitions: "", copyMarkdown: nil)),
        ]
        #expect(TranscriptMark.marks(in: items) == [
            .init(kind: .prompt, rowID: "p", text: "Why? Really"),
            .init(kind: .picture, rowID: "c", text: "p95 latency"),
            .init(kind: .failure, rowID: "e", text: "It broke"),
        ])
    }

    @Test func anAreaIsCutInWholePixels() throws {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let image = try #require(rep.cgImage)
        let area = MediaArea.pixels(CGRect(x: 0.5, y: 0.25, width: 0.25, height: 0.9), of: image)
        #expect(area == CGRect(x: 100, y: 25, width: 50, height: 75))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("area-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = try #require(MediaArea.save(area, of: image, backing: nil, directory: folder))
        #expect(NSBitmapImageRep(data: try Data(contentsOf: saved))?.pixelsWide == 50)
        let quote = try #require(MediaArea.quote(
            area, of: CGSize(width: 200, height: 100), in: URL(fileURLWithPath: "/a/shot.png"), at: nil, saved: saved))
        #expect(quote.picture == saved)
        #expect(quote.text == "shot.png, the area at x 100, y 25, 50 × 75 of 200 × 100 pixels (/a/shot.png)")
    }

    @Test func askingAboutAnAreaCarriesTheCut() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ask-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 300, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let file = folder.appendingPathComponent("shot.png")
        try #require(rep.representation(using: .png, properties: [:])).write(to: file)
        var asked: ComposerQuote?
        var isDismissed = false
        let viewer = MediaViewer(files: [file], index: 0, player: nil) { asked = $0 }
        viewer.onDismiss = { isDismissed = true }
        viewer.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
        viewer.layoutSubtreeIfNeeded()
        for _ in 0..<100 where viewer.areaButton.isHidden { try await Task.sleep(for: .milliseconds(20)) }
        viewer.toggleArea()
        let selector = try #require(viewer.area)
        #expect(selector.limits.width > 300)
        selector.begin(at: CGPoint(x: selector.limits.minX, y: selector.limits.minY))
        selector.extend(to: CGPoint(x: selector.limits.midX, y: selector.limits.midY))
        selector.end()
        selector.askPressed()
        for _ in 0..<100 where asked == nil { try await Task.sleep(for: .milliseconds(20)) }
        let picture = try #require(asked?.picture)
        defer { try? FileManager.default.removeItem(at: picture) }
        #expect(isDismissed)
        #expect(NSBitmapImageRep(data: try Data(contentsOf: picture))?.pixelsWide == 200)
    }
}
