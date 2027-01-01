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
        #expect(spec.csvWithUnits.hasPrefix("route,before (ms),after (ms)\n"))
        #expect(spec.spoken(220) == "220 ms")
        let revenue = ChartSpec(shape: .bar, title: "", unit: "$M", axis: "", labels: [], series: [])
        #expect(revenue.spoken(1.2) == "$1.2M")
        // Pointed at, a value is exact.
        #expect(spec.spoken(123_451) == "123,451 ms" && spec.spoken(1234.567) == "1,234.567 ms")
        #expect(spec.spoken(0.1 + 0.2) == "0.3 ms")
        #expect(spec.heading == "p95 latency" && revenue.heading.isEmpty)
        #expect(ChartSpec(headers: ["Test", "Duration (s)"], rows: [["a", "1"], ["b", "2"]])?.heading == "Duration")
    }

    @Test func whatIsNotOneStaysCode() {
        #expect(figure("swift", chart) == nil)
        #expect(figure("chart", "bar | t | ms\nroute, p95\ncheckout, fast") == nil)
        #expect(figure("chart", "pie | t\na, b\nc, 1") == nil)
        #expect(figure("chart", "bar\na, b\nc, 1\nc, 2") == nil)
        #expect(figure("compare", "Before: a.png\nAfter: /b.png") == nil)
        #expect(figure("compare", "Before: /a.sh\nAfter: /b.sh") == nil)
        // Cut short, it shows what there is.
        #expect(figure("chart", "bar | t | ms\nroute, p95") == nil)
        #expect(figure("compare", "Before: /a.png") == nil)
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

    @Test func aTableOfNumbersShowsAChartButtonBesideItself() throws {
        func table(_ value: String) -> MarkdownTable? {
            let rows = (1...30).map { "| build \($0) | \(value) |" }.joined(separator: "\n")
            guard case .table(let table)? = TranscriptMarkdown.parseBlocks("| Build | Time |\n|---|---|\n\(rows)").first
            else { return nil }
            return table
        }
        let numbers = TranscriptItem(id: "numbers", payload: .table(try #require(table("12 s"))))
        let words = TranscriptItem(id: "words", payload: .table(try #require(table("slow"))))
        let (scroll, doc) = transcript([numbers, words])
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        let view = try #require(doc.mountedViews["numbers"] as? TableBlockView)
        #expect(!view.chartButton.isHidden)
        // Clear of the grid, inside the row, and what a click there reaches.
        #expect(view.chartButton.frame.minX >= view.scrollView.documentView!.frame.maxX)
        #expect(view.chartButton.frame.maxX <= view.bounds.width)
        let middle = CGPoint(x: view.chartButton.frame.midX, y: view.chartButton.frame.midY)
        #expect(doc.hitTest(doc.convert(doc.convert(middle, from: view), to: doc.superview)) === view.chartButton)
        #expect(doc.rowAccessibilityActions(at: 0).map(\.name).contains(TableBlockView.chartActionTitle))
        #expect(!doc.rowAccessibilityActions(at: 1).map(\.name).contains(TableBlockView.chartActionTitle))
        // It follows a pinned header down.
        let top = view.chartButton.frame.minY
        view.pinHeader(toVisibleTop: 100)
        #expect(view.chartButton.frame.minY == top + 100)
        // The pinned copy is opaque, so it must not reach over the button.
        let pinned = try #require(view.subviews.last)
        #expect(!pinned.isHidden && pinned.frame.maxX <= view.chartButton.frame.minX)

        // A table that fills its row still leaves the button room.
        let wide = "| Build | Time |\n|---|---|\n| \(String(repeating: "long words ", count: 30)) | 1 s |\n| b | 2 s |"
        guard case .table(let full)? = TranscriptMarkdown.parseBlocks(wide).first else { throw CancellationError() }
        let filled = TableBlockView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        _ = filled.configure(
            table: full, width: 600, metrics: nil, typography: Typography.shared.snapshot,
            theme: .make(background: .black, foreground: .white), documentView: nil, selectedRange: nil)
        #expect(!filled.chartButton.isHidden && filled.chartButton.frame.maxX <= 600)
        #expect(filled.chartButton.frame.minX >= filled.scrollView.frame.maxX)

        // Reused for words, it is gone.
        guard case .table(let plain) = words.payload else { throw CancellationError() }
        _ = filled.configure(
            table: plain, width: 600, metrics: nil, typography: Typography.shared.snapshot,
            theme: .make(background: .black, foreground: .white), documentView: nil, selectedRange: nil)
        #expect(filled.chartButton.isHidden && filled.scrollView.frame.width == 600)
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
            block("a-1", "chart", chart),
            block("a-3", "compare", "Before: /gone/a.png\nAfter: /gone/b.png"),
        ])
        defer { withExtendedLifetime(scroll) {} }
        #expect(doc.layoutEngine.entries.map(\.height)
            == [ChartFigure.height, ComparisonView.fitted([nil, nil], width: 700).height])
        #expect(doc.mountedRow(forItemID: "a-1") is FigureRowView)
        #expect(doc.plainTextForCopy(at: 0) == chart)
    }

    private func comparison(_ code: String) -> ComparisonSpec? {
        guard case .comparison(let spec)? = figure("compare", code) else { return nil }
        return spec
    }

    @Test func pagesAreComparedNextToEachOther() throws {
        let pages = "Option A: /a.html | Dense\nOption B: /b.html"
        let spec = try #require(comparison(pages))
        #expect(spec.hasPages && !spec.hasClips)
        #expect(comparison("Before: /a.png\nAfter: /b.html") == nil)
        #expect(comparison("Before: /a.mp4\nAfter: /b.html") == nil)
        let size = CGSize(width: 1000, height: 625)
        func layout(_ spec: ComparisonSpec, width: CGFloat, count: Int = 2) -> ComparisonLayout {
            ComparisonView.layout(for: spec, sizes: Array(repeating: size, count: count), width: width, chosen: nil)
        }
        // Two designs don't line up under a divider, as two states of one would.
        #expect(layout(spec, width: 700) == .sideBySide)
        #expect(layout(spec, width: 400) == .stacked)
        #expect(layout(try #require(comparison("view: slider\n" + pages)), width: 700) == .slider)
        // Phones are narrow, so two fit at the size one would have.
        let phone = CGSize(width: 390, height: 844)
        #expect(ComparisonView.layout(for: spec, sizes: [phone, phone], width: 630, chosen: nil) == .sideBySide)
        #expect(layout(try #require(comparison(pages + "\nOption C: /c.html")), width: 400, count: 3) == .slideshow)
    }

    @Test func aComparisonMayNameItsView() throws {
        let sides = "Before: /a.png\nAfter: /b.png"
        #expect(try #require(comparison(sides)).layout == nil)
        #expect(comparison("view: side-by-side\n" + sides)?.layout == .sideBySide)
        #expect(comparison("View: Side by Side\n" + sides)?.layout == .sideBySide)
        #expect(comparison("view: stacked\n" + sides)?.layout == .stacked)
        #expect(comparison(sides + "\nview: slider")?.layout == .slider)
        // An unknown view still shows the pictures.
        let unknown = try #require(comparison("view: hologram\n" + sides))
        #expect(unknown.layout == nil && unknown.after.path == "/b.png")
        #expect(comparison("view: slider\nview: slider\n" + sides) == nil)
        #expect(comparison("note: x\n" + sides) == nil)
        // One still arriving leaves the pictures up.
        for part in ["v", "view", "view:", "view: sl"] {
            #expect(comparison(sides + "\n" + part) != nil)
        }
        #expect(comparison("View: /a.png\nAfter: /b.png")?.before.label == "View")
    }

    @Test func aSideCanSayWhatItShows() throws {
        let made = try #require(comparison("Before: /a.png | $25 off, not 25%\nAfter: </b c.png> |  A | B "))
        #expect(made.before.path == "/a.png" && made.before.description == "$25 off, not 25%")
        #expect(made.after.path == "/b c.png" && made.after.description == "A | B")
        let plain = try #require(comparison("Before: /a.png |\nAfter: /b|c.png"))
        #expect(!plain.isDescribed && plain.after.path == "/b|c.png")
        let barred = try #require(comparison("Before: /a|b.png | One\nAfter: /b.png"))
        #expect(barred.before.path == "/a|b.png" && barred.before.description == "One")
        #expect(made.isDescribed && comparison("Before: /a.png\nAfter: /b.png | x")?.isDescribed == true)
    }

    @Test func headersSitOverTheirPicturesInEveryView() throws {
        let long = String(repeating: "words to wrap ", count: 20)
        let made = try #require(comparison("Before: /a.png | Short\nAfter: /b.png | \(long)"))
        let plain = try #require(comparison("Before: /a.png\nAfter: /b.png"))
        for size in [CGSize(width: 1200, height: 800), CGSize(width: 40, height: 40), CGSize(width: 300, height: 1600)] {
            for layout in ComparisonLayout.available(for: 2) {
                for width in [CGFloat(300), 700, 1400] {
                    let sizes: [CGSize?] = [size, size]
                    let plan = ComparisonPlan(made, sizes: sizes, width: width, layout: layout)
                    let bare = ComparisonPlan(plain, sizes: sizes, width: width, layout: layout)
                    #expect(bare.captions.isEmpty && bare.size == ComparisonView.fitted(sizes, width: width, layout: layout))
                    // A header takes nothing from the pictures, and covers none of them.
                    #expect(plan.captions.count == 2 && plan.panes.map(\.size) == bare.panes.map(\.size))
                    #expect(!plan.captions.contains { header in plan.panes.contains { $0.intersects(header) } })
                    #expect(!plan.captions[0].intersects(plan.captions[1]) && plan.size.width <= width + 1)
                    // The view works its own frames out again from the size it was given.
                    #expect(ComparisonPlan(made, sizes: sizes, width: plan.size.width, layout: layout) == plan)
                }
            }
        }
    }

    @Test func threePicturesEachHaveAHeader() throws {
        let made = try #require(comparison("A: /a.png | One\nB: /b.png | \(String(repeating: "two ", count: 60))\nC: /c.png"))
        let plain = try #require(comparison("A: /a.png\nB: /b.png\nC: /c.png"))
        let sizes = [CGSize?](repeating: CGSize(width: 900, height: 600), count: 3)
        for layout in ComparisonLayout.available(for: 3) {
            for width in [CGFloat(320), 700, 1400] {
                let plan = ComparisonPlan(made, sizes: sizes, width: width, layout: layout)
                let bare = ComparisonPlan(plain, sizes: sizes, width: width, layout: layout)
                #expect(bare.captions.isEmpty && bare.size == ComparisonView.fitted(sizes, width: width, layout: layout))
                #expect(plan.captions.count == 3 && plan.panes.map(\.size) == bare.panes.map(\.size))
                #expect(!plan.captions.contains { header in plan.panes.contains { $0.intersects(header) } })
                #expect(plan.size.width <= width + 1)
            }
        }

        let row = FigureRowView(frame: CGRect(x: 0, y: 0, width: 700, height: 900))
        let height = row.configure(
            figure: .comparison(made), sourceLength: 1, sizes: sizes, width: 700,
            theme: .make(background: .black, foreground: .white), draws: true, ask: nil, layout: .slideshow)
        #expect(row.captions.map(\.isHidden) == [false, true, true])
        let view = try #require(row.comparison)
        view.layoutSubtreeIfNeeded()
        #expect(view.filmstrip.frame.maxY <= view.bounds.height + 1 && view.frame.maxY == height)
        #expect(view.canvas.frame.minY + view.frame.minY >= row.captions[1].frame.maxY)
        view.step(1)
        #expect(row.captions.map(\.isHidden) == [true, false, true])
        row.setHovered(true)
        #expect(!row.controls.isHidden)
        // On a low strip they would cover the arrow to the next slide.
        let strips = [CGSize?](repeating: CGSize(width: 1200, height: 100), count: 3)
        _ = row.configure(
            figure: .comparison(made), sourceLength: 1, sizes: strips, width: 700,
            theme: .make(background: .black, foreground: .white), draws: true, ask: nil, layout: .slideshow)
        #expect(row.controls.isHidden)

        let stage = ComparisonStage(made, sizes: sizes, layout: .slideshow, initialIndex: 2) { _ in }
        let viewer = MediaViewer(comparison: stage, ask: nil)
        viewer.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.captions.map(\.isHidden) == [true, true, false])
        let place = stage.frame
        stage.step(1)
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.captions.map(\.isHidden) == [false, true, true] && stage.frame == place)
        stage.pick(.sideBySide)
        #expect(viewer.captions.map(\.isHidden) == [false, false, false])
    }

    @Test func everyFigureHasTheSameButtons() throws {
        let sides = "Before: /gone/a.png | One\nAfter: /gone/b.png | Two"
        let drawing = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 640 300\"><rect width=\"9\" height=\"9\" fill=\"{{accent}}\"/></svg>"
        let size = CGSize(width: 1200, height: 800)
        for (language, code) in [("chart", chart), ("compare", sides), ("svg", drawing)] {
            let made = try #require(figure(language, code))
            let row = FigureRowView(frame: CGRect(x: 0, y: 0, width: 700, height: 600))
            let height = row.configure(
                figure: made, sourceLength: 1, sizes: [size, size], width: 700,
                theme: .make(background: .black, foreground: .white), draws: true, ask: nil,
                canExpandWidth: true, onToggleWidth: {})
            #expect(height == FigureRowView.height(of: made, sizes: [size, size], width: 700))
            #expect(row.controls.isHidden)
            row.setHovered(true)
            #expect(!row.controls.isHidden && row.controls.frame.width == MediaControls.width)
            #expect(row.controls.frame.maxX <= 692 && row.controls.expandButton?.isHidden == false)
            #expect(!row.captions.contains { $0.frame.intersects(row.controls.frame) })
            #expect(row.captions.count == (language == "compare" ? 2 : 0))
            #expect(row.figureMenu()?.items.prefix(2).map(\.title) == ["Open Large View", BlockActionButton.expandWidthTitle])
            row.setHovered(false)
            #expect(row.controls.isHidden)
        }
    }

    @Test func theLargeViewKeepsTheHeadersOffThePictures() throws {
        let spec = try #require(comparison("Before: /gone/a.png | One\nAfter: /gone/b.png | Two"))
        let size = CGSize(width: 1200, height: 800)
        let stage = ComparisonStage(spec, sizes: [size, size], layout: .sideBySide) { _ in }
        let viewer = MediaViewer(comparison: stage, ask: nil)
        viewer.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.captions.count == 2)
        #expect(viewer.captions.allSatisfy { $0.frame.maxY < stage.frame.minY && $0.frame.minY >= 44 })
        // One above the other when the pictures are.
        stage.pick(.stacked)
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.captions[0].frame.maxY < viewer.captions[1].frame.minY)
        #expect(viewer.captions[1].frame.maxY < stage.frame.minY)
        // Flipped to one picture, only its own shows.
        stage.flip(toFirst: false)
        #expect(viewer.captions.map(\.isHidden) == [true, false])
        stage.pick(.sideBySide)
        #expect(viewer.captions.map(\.isHidden) == [false, false])
    }

    @Test func theReaderThenTheWriterThenTheShapePicksTheView() throws {
        let sides = "Before: /a.png\nAfter: /b.png"
        let plain = try #require(comparison(sides))
        let beside = try #require(comparison("view: side-by-side\n" + sides))
        let slider = try #require(comparison("view: slider\n" + sides))
        let tall: [CGSize?] = [CGSize(width: 400, height: 800), CGSize(width: 400, height: 800)]
        let wide: [CGSize?] = [CGSize(width: 1440, height: 900), CGSize(width: 1440, height: 900)]
        func layout(
            _ spec: ComparisonSpec, _ sizes: [CGSize?], width: CGFloat = 700, chosen: ComparisonLayout? = nil
        ) -> ComparisonLayout {
            ComparisonView.layout(for: spec, sizes: sizes, width: width, chosen: chosen)
        }
        #expect(layout(plain, tall) == .sideBySide)
        #expect(layout(plain, wide) == .slider)
        #expect(layout(slider, tall) == .slider)
        #expect(layout(beside, wide) == .sideBySide)
        // Too small to read, unless the reader wants it anyway.
        #expect(layout(beside, wide, width: 400) == .slider)
        #expect(layout(beside, wide, width: 400, chosen: .sideBySide) == .sideBySide)
        #expect(layout(plain, tall, chosen: .slider) == .slider)
        // One picture has nothing to go beside.
        #expect(layout(beside, [tall[0], nil], chosen: .sideBySide) == .slider)
        for width in [300, 400, 700] as [CGFloat] {
            #expect(ComparisonView.fitted(wide, width: width, layout: .sideBySide).width <= width + 1)
        }
    }

    private func picture(_ size: CGSize, in folder: URL, named name: String) throws -> URL {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
            bitsPerPixel: 0))
        let file = folder.appendingPathComponent(name)
        try #require(rep.representation(using: .png, properties: [:])).write(to: file)
        return file
    }

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compare-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func comparisonFramesFollowTheThemeWithoutFramingCaptions() throws {
        let row = FigureRowView(frame: CGRect(x: 0, y: 0, width: 700, height: 900))
        let sizes = [CGSize?](repeating: CGSize(width: 900, height: 600), count: 2)
        for ext in ["png", "html", "mp4"] {
            let spec = try #require(comparison("A: /a.\(ext) | One\nB: /b.\(ext) | Two"))
            for ink in [NSColor.black, .brown] {
                let theme = TranscriptTheme.make(background: .white, foreground: ink)
                _ = row.configure(
                    figure: .comparison(spec), sourceLength: 1, sizes: sizes, width: 700,
                    theme: theme, draws: true, ask: nil, layout: .sideBySide)
                let layers = row.comparison?.subviews.compactMap { ($0 as? ComparisonCanvas)?.layer }
                    ?? [row.clips?.layer].compactMap { $0 }
                #expect(!layers.isEmpty)
                for layer in layers {
                    #expect(layer.borderWidth == 1 && layer.cornerRadius == 8 && layer.masksToBounds)
                    #expect(layer.borderColor == ink.withAlphaComponent(0.15).cgColor)
                }
                #expect(row.captions.allSatisfy { ($0.layer?.borderWidth ?? 0) == 0 })
            }
        }
    }

    @Test func theControlSwitchesOneComparison() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let size = CGSize(width: 1200, height: 800)
        let code = try "Before: \(picture(size, in: folder, named: "a.png").path)\nAfter: "
            + picture(size, in: folder, named: "b.png").path
        let (scroll, doc) = transcript([block("a-1", "compare", code), block("a-3", "compare", code)])
        defer { withExtendedLifetime(scroll) {} }
        let row = try #require(doc.mountedRow(forItemID: "a-1") as? FigureRowView)
        let other = try #require(doc.mountedRow(forItemID: "a-3") as? FigureRowView)
        let control = try #require(row.layoutControl)
        #expect(row.comparison?.arrangement == .slider)
        let before = doc.layoutEngine.entries.map(\.height)
        // The transcript takes most clicks for itself.
        let middle = control.convert(CGPoint(x: control.bounds.midX, y: control.bounds.midY), to: doc.superview)
        #expect(doc.hitTest(middle)?.isDescendant(of: control) == true)

        let place = control.convert(control.bounds, to: doc)
        control.selectedSegment = 1
        control.sendAction(control.action, to: control.target)
        #expect(row.comparison?.arrangement == .sideBySide)
        #expect(other.comparison?.arrangement == .slider)
        #expect(control.convert(control.bounds, to: doc) == place)
        let after = doc.layoutEngine.entries.map(\.height)
        #expect(after[0] < before[0] && after[1] == before[1])
        #expect(doc.rowAccessibilityActions(at: 0).map(\.name) == ["Open large view", "Show Slider", "Show Stacked"])
    }

    @Test func pickingTheViewAlreadyShownKeepsFollowing() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let size = CGSize(width: 1200, height: 800)
        let code = try "Before: \(picture(size, in: folder, named: "a.png").path)\nAfter: "
            + picture(size, in: folder, named: "b.png").path
        let (scroll, doc) = transcript([block("a-1", "compare", code)])
        defer { withExtendedLifetime(scroll) {} }
        #expect(doc.following.followsBottom)
        doc.showComparison(as: .slider, inRow: "a-1")
        #expect(doc.following.followsBottom)
        doc.showComparison(as: .sideBySide, inRow: "a-1")
        #expect(!doc.following.followsBottom)
    }

    @Test func resizingNeverSwapsTheView() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let size = CGSize(width: 1440, height: 900)
        let code = try "view: side-by-side\nBefore: \(picture(size, in: folder, named: "a.png").path)\nAfter: "
            + picture(size, in: folder, named: "b.png").path
        let figure = try #require(figure("compare", code))
        let previews = MarkdownImage.Previews()
        func layout(_ width: CGFloat, isDrawn: Bool = true) -> ComparisonLayout {
            previews.layout(of: figure, row: "a", width: width, isDrawn: isDrawn)
        }
        #expect(layout(400, isDrawn: false) == .slider)
        #expect(layout(700) == .sideBySide)
        #expect(layout(400) == .sideBySide && layout(400, isDrawn: false) == .sideBySide)
        #expect(previews.choose(.slider, row: "a"))
        #expect(layout(700) == .slider)
    }

    private func largeView(_ layout: ComparisonLayout) throws -> (ComparisonStage, MediaViewer, () -> [ComparisonLayout]) {
        let spec = try #require(comparison("Before: /gone/a.png\nAfter: /gone/b.png"))
        let size = CGSize(width: 1200, height: 800)
        var picked: [ComparisonLayout] = []
        let stage = ComparisonStage(spec, sizes: [size, size], layout: layout) { picked.append($0) }
        let viewer = MediaViewer(comparison: stage, ask: nil)
        viewer.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
        viewer.layoutSubtreeIfNeeded()
        return (stage, viewer, { picked })
    }

    private func arrow(_ keyCode: UInt16) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode))
    }

    @Test func largePicturesSideBySideMoveAsOne() throws {
        let (stage, viewer, _) = try largeView(.sideBySide)
        defer { withExtendedLifetime(viewer) {} }
        try #require(stage.zooms.count == 2)
        for (leader, follower) in [(0, 1), (1, 0)] {
            let leader = stage.zooms[leader], follower = stage.zooms[follower]
            leader.zoom(by: 3)
            leader.contentView.scroll(to: CGPoint(x: 120, y: 90))
            leader.reflectScrolledClipView(leader.contentView)
            #expect(abs(follower.magnification - leader.magnification) < 0.001)
            #expect(abs(follower.contentView.bounds.minX - leader.contentView.bounds.minX) < 1)
            #expect(abs(follower.contentView.bounds.minY - leader.contentView.bounds.minY) < 1)
            leader.fit()
            #expect(abs(follower.magnification - leader.magnification) < 0.001)
        }
    }

    @Test func flippingNamesOnlyThePictureShowing() throws {
        let (stage, viewer, picked) = try largeView(.sideBySide)
        #expect(stage.labels.map(\.isHidden) == [false, false])
        #expect(viewer.handles(try arrow(123)))
        viewer.layoutSubtreeIfNeeded()
        #expect(stage.arrangement == .slider && stage.labels.map(\.isHidden) == [false, true])
        #expect(viewer.handles(try arrow(124)))
        #expect(stage.labels.map(\.isHidden) == [true, false])
        // A detail zoomed in on stays in view.
        stage.zooms[0].zoom(by: 3)
        let zoomed = stage.zooms[0].magnification
        stage.pick(.sideBySide)
        #expect(stage.zooms.count == 2 && abs(stage.zooms[1].magnification - zoomed) < 0.001)
        #expect(viewer.handles(try arrow(123)))
        #expect(abs(stage.zooms[0].magnification - zoomed) < 0.001)
        // Flipping is only a look; the control's choice is kept.
        #expect(picked() == [.sideBySide])
        stage.pick(.sideBySide)
        viewer.layoutSubtreeIfNeeded()
        #expect(stage.zooms.count == 2 && stage.labels.map(\.isHidden) == [false, false])
        #expect(picked() == [.sideBySide, .sideBySide])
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

    @Test func wideFiguresAndStandaloneImagesBreakOutCenteredWithoutMovingTheControl() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let wideA = try picture(CGSize(width: 1200, height: 800), in: folder, named: "wide-a.png")
        let wideB = try picture(CGSize(width: 1200, height: 800), in: folder, named: "wide-b.png")
        let smallA = try picture(CGSize(width: 200, height: 150), in: folder, named: "small-a.png")
        let smallB = try picture(CGSize(width: 200, height: 150), in: folder, named: "small-b.png")
        let wideImg = try picture(CGSize(width: 1600, height: 640), in: folder, named: "diagram.png")

        let scroll = TranscriptScrollView(
            typography: .shared, theme: .make(background: .black, foreground: .white))
        scroll.frame = CGRect(x: 0, y: 0, width: 2280, height: 2400)
        scroll.scrollerStyle = .overlay
        scroll.layoutSubtreeIfNeeded()
        let doc = scroll.transcriptDocumentView
        doc.updateAppearance(
            typography: TypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false),
            theme: .make(background: .black, foreground: .white))
        func currentColumn() -> TranscriptDocumentView.Column {
            doc.columnMetrics(forAvailableWidth: doc.bounds.width)
        }
        let column = currentColumn()
        #expect(column.figureWidth == TranscriptDocumentView.maxFigureWidth)
        #expect(column.chartWidth > column.proseWidth)

        doc.setItems([
            block("chart", "chart", chart),
            block("wide-cmp", "compare", "view: side-by-side\nBefore: \(wideA.path)\nAfter: \(wideB.path)"),
            block("small-cmp", "compare", "view: side-by-side\nBefore: \(smallA.path)\nAfter: \(smallB.path)"),
            TranscriptItem(id: "wide-img", payload: .prose(
                markdown: "![Architecture](\(wideImg.path))", referenceDefinitions: "", copyMarkdown: nil)),
            TranscriptItem(id: "prose", payload: .prose(
                markdown: "Ordinary paragraph.", referenceDefinitions: "", copyMarkdown: nil)),
        ], pinToBottom: false)
        scroll.layoutSubtreeIfNeeded()

        // At rest, charts, comparisons, and standalone images all align to the clean prose column.
        let restCol = currentColumn()
        for i in 0...4 {
            let span = doc.rowSpan(at: i)
            #expect(span.width == restCol.proseWidth)
            #expect(span.x == restCol.originX)
        }

        // Chart offers its inline Expand button and breaks out centered to chartWidth on click.
        let chartRow = try #require(doc.mountedRow(forItemID: "chart") as? FigureRowView)
        #expect(chartRow.controls.expandButton?.isHidden == false)
        chartRow.controls.expandButton?.performClick(nil)
        let chartCol = currentColumn()
        let chartSpan = doc.rowSpan(at: 0)
        #expect(chartSpan.width == chartCol.chartWidth)
        #expect(chartSpan.x == chartCol.centeredMinX(forWidth: chartSpan.width))
        chartRow.controls.expandButton?.performClick(nil)
        #expect(doc.rowSpan(at: 0).width == currentColumn().proseWidth)

        // Wide side-by-side comparison expands symmetrically beyond prose up to figureWidth on click,
        // while keeping its layout control anchored at the prose column's left edge.
        let row = try #require(doc.mountedRow(forItemID: "wide-cmp") as? FigureRowView)
        let control = try #require(row.layoutControl)
        #expect(row.controls.expandButton?.isHidden == false)
        let beforePlace = control.convert(control.bounds, to: doc)
        #expect(abs(beforePlace.minX - currentColumn().originX) < 1)
        row.controls.expandButton?.performClick(nil)
        let cmpCol = currentColumn()
        let wideSpan = doc.rowSpan(at: 1)
        #expect(wideSpan.width > cmpCol.wideWidth)
        #expect(wideSpan.width <= cmpCol.figureWidth)
        #expect(wideSpan.x == cmpCol.centeredMinX(forWidth: wideSpan.width))
        let afterPlace = control.convert(control.bounds, to: doc)
        #expect(abs(afterPlace.minX - cmpCol.originX) < 1)

        // Small comparison does not offer Expand and stays on the prose column.
        let smallRow = try #require(doc.mountedRow(forItemID: "small-cmp") as? FigureRowView)
        #expect(smallRow.controls.expandButton?.isHidden == true)
        #expect(doc.rowSpan(at: 2).width == currentColumn().proseWidth)

        // Expanding a wide standalone image in place widens it centered up to wideWidth.
        doc.toggleImage(0, inRow: "wide-img")
        let imgCol = currentColumn()
        let imgSpan = doc.rowSpan(at: 3)
        #expect(imgSpan.width > imgCol.proseWidth)
        #expect(imgSpan.width <= imgCol.wideWidth)
        #expect(imgSpan.x == imgCol.centeredMinX(forWidth: imgSpan.width))
        doc.toggleImage(0, inRow: "wide-img")
        #expect(doc.rowSpan(at: 3).width == currentColumn().proseWidth)

        // List-indented figures stay inside the indented prose column and hide Expand.
        let longPathChart = "bar | " + String(repeating: "very long chart title ", count: 8) + " | ms\n"
            + "route, before, after\n" + String(repeating: "segment_", count: 16) + ", 10, 5"
        let listIndent = MarkdownIndent(listMaxIndices: [nil])
        let indentedChart = TranscriptItem(
            id: "indented-chart",
            payload: .codeBlock(
                language: "chart", code: longPathChart, fullCopyCode: longPathChart,
                showHeader: true, groupID: nil, indent: listIndent))
        // A wide landscape image that is not height-capped at prose width still reports
        // `canExpand == true` when `expandedColumnWidth` gives it room to grow.
        let wideLandscape = try picture(CGSize(width: 1000, height: 400), in: folder, named: "landscape.png")
        doc.setItems([
            indentedChart,
            TranscriptItem(id: "expandable-img", payload: .prose(
                markdown: "![Wide Landscape](\(wideLandscape.path))", referenceDefinitions: "", copyMarkdown: nil)),
        ], pinToBottom: false)
        scroll.layoutSubtreeIfNeeded()

        let expectedIndent = indentedChart.leadingIndent(typography: doc.typography)
        let indentedSpan = doc.rowSpan(at: 0)
        #expect(indentedSpan.x == column.originX + expectedIndent)
        #expect(indentedSpan.width == column.proseWidth - expectedIndent)
        let indentedRow = try #require(doc.mountedRow(forItemID: "indented-chart") as? FigureRowView)
        #expect(indentedRow.controls.expandButton?.isHidden == true)

        let imgRow = try #require(doc.mountedRow(forItemID: "expandable-img") as? ProseRowView)
        let imgButton = try #require(imgRow.imageButtons.first)
        let imgRestCol = currentColumn()
        #expect(imgButton.columnWidth == imgRestCol.proseWidth - ProseRowView.textInsetX * 2)
        #expect(imgButton.expandedColumnWidth == imgRestCol.wideWidth - ProseRowView.textInsetX * 2)
        // Without expandedColumnWidth it would not expand (uncapped at prose width); with it, it can.
        #expect(!imgButton.preview.canExpand(fitting: imgButton.columnWidth))
        #expect(imgButton.preview.canExpand(fitting: imgButton.columnWidth, expandedWidth: imgButton.expandedColumnWidth))
        imgButton.image = NSImage(size: CGSize(width: 1000, height: 400))
        #expect(imgButton.canExpand)
    }

    @Test func autoPromotedComparisonClearsExpandOnSliderSwitchAndReload() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-cmp-reset-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let before = try picture(CGSize(width: 1440, height: 900), in: folder, named: "before.png")
        let after = try picture(CGSize(width: 1440, height: 900), in: folder, named: "after.png")
        let scroll = TranscriptScrollView(typography: .shared, theme: .make(background: .black, foreground: .white))
        scroll.frame = CGRect(x: 0, y: 0, width: 1800, height: 1400)
        scroll.layoutSubtreeIfNeeded()
        let doc = scroll.transcriptDocumentView
        let item = block("cmp", "compare", "Before: \(before.path)\nAfter: \(after.path)")
        doc.setItems([item], pinToBottom: false)
        scroll.layoutSubtreeIfNeeded()

        // Wide 1440x900 images default to slider at prose width; clicking Expand auto-promotes
        // to side-by-side and widens past prose.
        let row = try #require(doc.mountedRow(forItemID: "cmp") as? FigureRowView)
        #expect(row.comparison?.arrangement == .slider)
        #expect(row.controls.expandButton?.isHidden == false)
        row.controls.expandButton?.performClick(nil)
        let expandedCol = doc.columnMetrics(forAvailableWidth: doc.bounds.width)
        #expect(doc.isWidthExpanded(item))
        #expect(row.comparison?.arrangement == .sideBySide)
        #expect(doc.rowSpan(at: 0).width > expandedCol.proseWidth)

        // Switching explicitly back to Slider (which fits within prose width) clears the
        // width-expanded state instead of leaving a no-op "Shrink in answer" button.
        doc.showComparison(as: .slider, inRow: "cmp")
        #expect(!doc.isWidthExpanded(item))
        #expect(row.comparison?.arrangement == .slider)
        #expect(doc.rowSpan(at: 0).width == doc.columnMetrics(forAvailableWidth: doc.bounds.width).proseWidth)

        // A fresh auto-promoted comparison loses its automatic side-by-side layout on `setItems`
        // reload so the reloaded transcript does not get stuck in side-by-side.
        let item2 = block("cmp2", "compare", "Before: \(before.path)\nAfter: \(after.path)")
        doc.setItems([item2], pinToBottom: false)
        scroll.layoutSubtreeIfNeeded()
        doc.toggleRowWidth(for: "cmp2")
        let row2 = try #require(doc.mountedRow(forItemID: "cmp2") as? FigureRowView)
        #expect(row2.comparison?.arrangement == .sideBySide)

        doc.setItems([item2], pinToBottom: false)
        scroll.layoutSubtreeIfNeeded()
        let reloadedRow = try #require(doc.mountedRow(forItemID: "cmp2") as? FigureRowView)
        #expect(!doc.isWidthExpanded(item2))
        #expect(reloadedRow.comparison?.arrangement == .slider)
    }

    @Test func wideStripsDefaultToStackedAndStackInLargeView() throws {
        let sides = "Before: /a.png\nAfter: /b.png"
        let plain = try #require(comparison(sides))
        let beside = try #require(comparison("view: side-by-side\n" + sides))
        let slider = try #require(comparison("view: slider\n" + sides))
        let stacked = try #require(comparison("view: stacked\n" + sides))
        let banner: [CGSize?] = [CGSize(width: 1580, height: 320), CGSize(width: 1580, height: 320)]
        let smallBadge: [CGSize?] = [CGSize(width: 200, height: 60), CGSize(width: 200, height: 60)]
        let regular: [CGSize?] = [CGSize(width: 1200, height: 800), CGSize(width: 1200, height: 800)]

        #expect(ComparisonView.isWideStrip(banner))
        #expect(!ComparisonView.isWideStrip(regular))
        #expect(!ComparisonView.isWideStrip([nil, nil]))
        #expect(ComparisonView.layout(for: plain, sizes: banner, width: 448, chosen: nil) == .stacked)
        #expect(ComparisonView.layout(for: plain, sizes: banner, width: 700, chosen: nil) == .stacked)
        // Explicit writer choices stay honored; narrow side-by-side falls back to stacked for strips.
        #expect(ComparisonView.layout(for: slider, sizes: banner, width: 448, chosen: nil) == .slider)
        #expect(ComparisonView.layout(for: stacked, sizes: regular, width: 700, chosen: nil) == .stacked)
        #expect(ComparisonView.layout(for: beside, sizes: banner, width: 400, chosen: nil) == .stacked)
        // Tiny strips that fit side by side without shrinking still sit side by side.
        #expect(ComparisonView.layout(for: plain, sizes: smallBadge, width: 700, chosen: nil) == .sideBySide)

        // Fitted size keeps stacked panes within width and maxHeight.
        let fitted = ComparisonView.fitted(banner, width: 448, layout: .stacked)
        #expect(fitted.width <= 448 + 1)
        #expect(fitted.height <= ComparisonView.maxHeight + 1)
        let stackedView = ComparisonView(plain)
        stackedView.sizes = banner
        stackedView.show(.stacked)
        stackedView.frame = CGRect(origin: .zero, size: fitted)
        stackedView.layoutSubtreeIfNeeded()
        #expect(stackedView.canvas.frame.width == fitted.width)
        #expect(stackedView.canvas.frame.maxY + ComparisonView.gap <= fitted.height)

        // Large view stacks its two paired ZoomViews vertically, places labels in each pane,
        // pairs zoom/pan, and flips cleanly with left/right arrows.
        let (stage, viewer, picked) = try largeView(.stacked)
        defer { withExtendedLifetime(viewer) {} }
        try #require(stage.zooms.count == 2)
        #expect(stage.zooms[0].frame.minX == stage.zooms[1].frame.minX)
        #expect(stage.zooms[0].frame.maxY < stage.zooms[1].frame.minY)
        #expect(stage.labels.map(\.isHidden) == [false, false])
        #expect(stage.labels[0].frame.maxY < stage.labels[1].frame.minY)
        stage.zooms[0].zoom(by: 2.5)
        #expect(abs(stage.zooms[1].magnification - stage.zooms[0].magnification) < 0.001)
        #expect(viewer.handles(try arrow(123)))
        viewer.layoutSubtreeIfNeeded()
        #expect(stage.arrangement == .slider && stage.labels.map(\.isHidden) == [false, true])
        stage.pick(.stacked)
        viewer.layoutSubtreeIfNeeded()
        #expect(stage.arrangement == .stacked && picked() == [.stacked])
    }

    @Test func answerFigureRendersInlineInPeekAndDetectsMissingFiles() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let bannerA = try picture(CGSize(width: 1580, height: 320), in: folder, named: "running.png")
        let bannerB = try picture(CGSize(width: 1580, height: 320), in: folder, named: "finished.png")
        let darkTheme = TranscriptTheme.make(background: .black, foreground: .white)
        let lightTheme = TranscriptTheme.make(background: .white, foreground: .black)
        let previews = MarkdownImage.Previews()

        // Missing comparison files (images or videos) are detected for Peek's quiet fallback,
        // while a comparison with one existing side still renders.
        let missingSpec = try #require(comparison("Old: /gone/a.png\nNew: /gone/b.png"))
        #expect(AnswerFigure.isUnavailable(missingSpec, rowID: "missing", imagePreviews: previews))
        let missingClips = try #require(comparison("Old: /gone/a.mp4\nNew: /gone/b.mp4"))
        #expect(missingClips.hasClips)
        #expect(AnswerFigure.isUnavailable(missingClips, rowID: "missing-clips", imagePreviews: previews))
        let halfMissing = try #require(comparison("Old: \(bannerA.path)\nNew: /gone/b.png"))
        #expect(!AnswerFigure.isUnavailable(halfMissing, rowID: "half-missing", imagePreviews: previews))

        // Existing comparison renders inline and defaults wide strips to stacked.
        let bannerCode = "Running: \(bannerA.path)\nFinished: \(bannerB.path)"
        let bannerFigure = try #require(figure("compare", bannerCode))
        guard case .comparison(let bannerSpec) = bannerFigure else { return #expect(Bool(false)) }
        #expect(!AnswerFigure.isUnavailable(bannerSpec, rowID: "banner", imagePreviews: previews))

        // Zero width probe never inflates to a 480 pt minimum; nil falls back to 480.
        let zeroFit = AnswerFigure.fittedSize(
            for: bannerFigure, proposedWidth: 0, rowID: "banner", imagePreviews: previews)
        #expect(zeroFit.width == 1)
        let idealFit = AnswerFigure.fittedSize(
            for: bannerFigure, proposedWidth: nil, rowID: "banner", imagePreviews: previews)
        #expect(idealFit.width == 480)
        let stackedFit = AnswerFigure.fittedSize(
            for: bannerFigure, proposedWidth: 448, rowID: "banner", imagePreviews: previews)

        let host = AnswerFigureHostView(frame: CGRect(x: 0, y: 0, width: 448, height: stackedFit.height))
        var chosen: ComparisonLayout?
        func push(theme: TranscriptTheme = darkTheme) {
            host.update(
                figure: bannerFigure, sourceLength: bannerCode.count, rowID: "banner",
                imagePreviews: previews, theme: theme, chosenLayout: chosen
            ) { layout in
                _ = previews.choose(layout, row: "banner")
                chosen = layout
                push(theme: theme)
            }
        }
        push()
        host.layoutSubtreeIfNeeded()
        #expect(host.appearance?.name == .darkAqua)
        #expect(host.figureRow.comparison?.arrangement == .stacked)
        let control = try #require(host.figureRow.layoutControl)
        #expect(control.segmentCount == ComparisonLayout.available(for: 2).count)
        control.selectedSegment = 0
        control.sendAction(control.action, to: control.target)
        #expect(chosen == .slider)
        #expect(host.figureRow.comparison?.arrangement == .slider)
        let sliderFit = AnswerFigure.fittedSize(
            for: bannerFigure, proposedWidth: 448, rowID: "banner", imagePreviews: previews)
        #expect(sliderFit.height < stackedFit.height)

        // Recreating a host view while `imagePreviews` persists keeps `isChosen` / `largeLayout`.
        let recreated = AnswerFigureHostView(frame: CGRect(x: 0, y: 0, width: 448, height: sliderFit.height))
        recreated.update(
            figure: bannerFigure, sourceLength: bannerCode.count, rowID: "banner",
            imagePreviews: previews, theme: lightTheme, chosenLayout: nil, onChoose: { _ in })
        recreated.layoutSubtreeIfNeeded()
        #expect(recreated.appearance?.name == .aqua)
        #expect(recreated.figureRow.comparison?.arrangement == .slider)
        #expect(recreated.figureRow.comparison?.largeLayout == .slider)

        // Chart figures render inline and survive narrow widths without null geometry.
        let chartFigure = try #require(figure("chart", chart))
        let chartHost = AnswerFigureHostView(frame: CGRect(x: 0, y: 0, width: 20, height: ChartFigure.height))
        chartHost.update(
            figure: chartFigure, sourceLength: chart.count, rowID: "chart",
            imagePreviews: previews, theme: darkTheme, chosenLayout: nil, onChoose: { _ in })
        chartHost.layoutSubtreeIfNeeded()
        #expect(chartHost.figureRow.comparison == nil && chartHost.figureRow.clips == nil)
        #expect(chartHost.figureRow.frame.height == ChartFigure.height)
    }

    @Test func multiItemComparisonsParseAndChooseLayoutWithoutSlider() throws {
        let triple = "Current: /now.png\nOption A: /a.png\nOption B: /b.png"
        let spec = try #require(comparison(triple))
        #expect(!spec.isPair && spec.sides.count == 3)
        #expect(spec.files.map(\.path) == ["/now.png", "/a.png", "/b.png"])
        #expect(comparison("view: slideshow\n" + triple)?.layout == .slideshow)
        #expect(comparison("view: slide show\n" + triple)?.layout == .slideshow)
        #expect(comparison("Before: /a.png\nAfter: /b.png\nClip: /c.mp4") == nil)
        #expect(comparison(triple + "\nnote: bad") == nil)

        let available = ComparisonLayout.available(for: 3)
        #expect(!available.contains(.slider))
        #expect(available == [.slideshow, .sideBySide, .stacked])

        let wideShot = CGSize(width: 1440, height: 900)
        let wideSizes: [CGSize?] = [wideShot, wideShot, wideShot]
        let stripSizes: [CGSize?] = Array(repeating: CGSize(width: 1488, height: 174), count: 3)
        let tallSizes: [CGSize?] = Array(repeating: CGSize(width: 360, height: 760), count: 3)

        // Narrower width falls back to slideshow; wide enough uses side-by-side.
        #expect(ComparisonView.layout(for: spec, sizes: wideSizes, width: 680, chosen: nil) == .slideshow)
        #expect(ComparisonView.layout(for: spec, sizes: wideSizes, width: 900, chosen: nil) == .sideBySide)
        // Tall narrow screenshots fit side-by-side at prose width, slideshow when very narrow.
        #expect(ComparisonView.layout(for: spec, sizes: tallSizes, width: 700, chosen: nil) == .sideBySide)
        #expect(ComparisonView.layout(for: spec, sizes: tallSizes, width: 420, chosen: nil) == .slideshow)
        // Wide strips default to stacked.
        #expect(ComparisonView.layout(for: spec, sizes: stripSizes, width: 680, chosen: nil) == .stacked)
        // Slider is never chosen for 3+ images, even if requested.
        let askedSlider = try #require(comparison("view: slider\n" + triple))
        #expect(ComparisonView.layout(for: askedSlider, sizes: wideSizes, width: 680, chosen: .slider) == .slideshow)
        #expect(ComparisonView.layout(for: askedSlider, sizes: wideSizes, width: 900, chosen: nil) == .sideBySide)
    }

    @Test func inlineSlideshowNavigatesViaControlsAndFilmstripWithoutSlider() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let size = CGSize(width: 1440, height: 900)
        let a = try picture(size, in: folder, named: "now.png")
        let b = try picture(size, in: folder, named: "a.png")
        let c = try picture(size, in: folder, named: "b.png")
        let code = "Current: \(a.path)\nOption A: \(b.path)\nOption B: \(c.path)"
        let (scroll, doc) = transcript([block("multi-1", "compare", code)])
        defer { withExtendedLifetime(scroll) {} }
        scroll.layoutSubtreeIfNeeded()

        let row = try #require(doc.mountedRow(forItemID: "multi-1") as? FigureRowView)
        let control = try #require(row.layoutControl)
        let view = try #require(row.comparison)
        #expect(control.layouts == [.slideshow, .sideBySide, .stacked])
        #expect(!control.layouts.contains(.slider))
        #expect(view.arrangement == .slideshow)
        #expect(view.currentIndex == 0)
        #expect(!view.filmstrip.isHidden && view.filmstrip.tiles.count == 3)

        // Hit-testing through TranscriptDocumentView reaches prev/next and filmstrip tiles.
        let nextCenter = view.nextButton.convert(
            CGPoint(x: view.nextButton.bounds.midX, y: view.nextButton.bounds.midY), to: doc.superview)
        #expect(doc.hitTest(nextCenter) === view.nextButton)
        let thirdTile = view.filmstrip.tiles[2]
        let tileCenter = thirdTile.convert(
            CGPoint(x: thirdTile.bounds.midX, y: thirdTile.bounds.midY), to: doc.superview)
        #expect(doc.hitTest(tileCenter) === thirdTile)

        let initialHeight = doc.layoutEngine.entries[0].height
        view.step(1, animated: false)
        #expect(view.currentIndex == 1)
        view.selectSlide(2, animated: false)
        #expect(view.currentIndex == 2)
        view.step(1, animated: false)
        #expect(view.currentIndex == 0)
        #expect(doc.layoutEngine.entries[0].height == initialHeight)

        // Switching to Side by Side hides the filmstrip and adjusts row height.
        control.selectedSegment = 1
        control.sendAction(control.action, to: control.target)
        #expect(view.arrangement == .sideBySide)
        #expect(view.filmstrip.isHidden)
        #expect(doc.layoutEngine.entries[0].height < initialHeight)
    }

    @Test func largeMultiComparisonPairsThreeZoomsAndStepsSlideshow() throws {
        let spec = try #require(comparison("One: /gone/1.png\nTwo: /gone/2.png\nThree: /gone/3.png"))
        let size = CGSize(width: 1200, height: 800)
        var picked: [ComparisonLayout] = []
        let stage = ComparisonStage(spec, sizes: [size, size, size], layout: .sideBySide, initialIndex: 1) {
            picked.append($0)
        }
        let viewer = MediaViewer(comparison: stage, ask: nil)
        viewer.frame = CGRect(x: 0, y: 0, width: 1200, height: 760)
        viewer.layoutSubtreeIfNeeded()
        defer { withExtendedLifetime(viewer) {} }

        // All 3 panes zoom and pan together.
        try #require(stage.zooms.count == 3)
        #expect(viewer.filmstrip?.isHidden == true)
        stage.zooms[0].zoom(by: 2.5)
        for follower in stage.zooms.dropFirst() {
            #expect(abs(follower.magnification - stage.zooms[0].magnification) < 0.001)
        }

        // Arrow keys switch into single-frame slideshow while preserving zoom and showing filmstrip.
        let zoomed = stage.zooms[0].magnification
        #expect(viewer.handles(try arrow(124)))
        viewer.layoutSubtreeIfNeeded()
        #expect(stage.arrangement == .slideshow && stage.activeIndex == 2)
        #expect(viewer.filmstrip?.isHidden == false)
        #expect(abs(stage.zooms[0].magnification - zoomed) < 0.001)
        // Number key "1" jumps to slide 0.
        let oneKey = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18))
        #expect(viewer.handles(oneKey))
        #expect(stage.activeIndex == 0)
        // Stepping never mutates the persisted layout choice.
        #expect(picked.isEmpty)
        stage.pick(.stacked)
        viewer.layoutSubtreeIfNeeded()
        #expect(stage.arrangement == .stacked && stage.zooms.count == 3 && picked == [.stacked])
    }

    @Test func sessionAssetsCollectsDeduplicatesAndFiltersReadableFiles() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = try picture(CGSize(width: 400, height: 300), in: folder, named: "a.png")
        let b = try picture(CGSize(width: 400, height: 300), in: folder, named: "b.png")
        let c = try picture(CGSize(width: 400, height: 300), in: folder, named: "c.png")
        let svg = "<svg viewBox=\"0 0 100 60\"><title>Flow</title><rect width=\"100\" height=\"60\" fill=\"{{accent}}\"/></svg>"

        let items = [
            TranscriptItem(id: "p1", payload: .prompt(label: "", text: "\(a.path) look at this", isSide: false)),
            block("cmp1", "compare", "Current: \(a.path)\nOption A: \(b.path)\nMissing: /gone/nope.png"),
            TranscriptItem(id: "prose1", payload: .prose(
                markdown: "![Extra](\(c.path))", referenceDefinitions: "", copyMarkdown: nil)),
            block("svg1", "svg", svg),
        ]
        let (scroll, doc) = transcript(items)
        defer { withExtendedLifetime(scroll) {} }

        let candidates = SessionAssets.candidates(in: items, baseDirectory: nil) { item in
            guard case .prose(let md, let defs, _, _, let indent, _) = item.payload else { return nil }
            return doc.cachedProseAttributedString(for: item.id, markdown: md, referenceDefinitions: defs, indent: indent)
        }
        // `a.png` was deduplicated and upgraded from filename to the comparison's "Current" label.
        #expect(candidates.map(\.title) == ["Current", "Option A", "Missing", "c.png", "Flow"])
        let readable = SessionAssets.filterReadable(candidates)
        #expect(readable.map(\.title) == ["Current", "Option A", "c.png", "Flow"])
        #expect(readable.last?.drawing != nil)
    }

    @Test func multiFileGalleryHandlesArrowsHomeEndAndAutoPlayCleanly() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = try picture(CGSize(width: 400, height: 300), in: folder, named: "a.png")
        let b = try picture(CGSize(width: 400, height: 300), in: folder, named: "b.png")
        let c = try picture(CGSize(width: 400, height: 300), in: folder, named: "c.png")

        let viewer = MediaViewer(
            files: [a, b, c], index: 0, player: nil, ask: nil,
            titles: ["First", "Second", "Third"], rowIDs: ["r1", "r2", "r3"])
        viewer.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
        viewer.layoutSubtreeIfNeeded()
        defer { viewer.close() }

        #expect(viewer.shown.file == a)
        // The slides sit between the header and the picture.
        let strip = try #require(viewer.filmstrip)
        let picture = try #require(viewer.shown.view)
        #expect(strip.frame.minY >= viewer.headerFrame.maxY && strip.frame.maxY <= picture.frame.minY)
        // Left arrow wraps backward to the last slide (never swallowed by comparison case).
        #expect(viewer.handles(try arrow(123)))
        #expect(viewer.shown.file == c)
        // Right arrow advances back to first slide.
        #expect(viewer.handles(try arrow(124)))
        #expect(viewer.shown.file == a)
        // End jumps to last, Home jumps to first.
        #expect(viewer.handles(try arrow(119)))
        #expect(viewer.shown.file == c)
        #expect(viewer.handles(try arrow(115)))
        #expect(viewer.shown.file == a)

        // Auto-play stays active across programmatic slide steps and stops on close.
        viewer.toggleAutoPlay()
        #expect(viewer.isAutoPlaying)
        viewer.jump(to: 1)
        #expect(viewer.shown.file == b && viewer.isAutoPlaying)
        viewer.close()
        #expect(!viewer.isAutoPlaying)

        // Home/End in a 2-image comparison leaves ComparisonStage intact.
        let (stage, pairViewer, _) = try largeView(.sideBySide)
        defer { pairViewer.close() }
        #expect(!pairViewer.handles(try arrow(119)))
        #expect(!pairViewer.handles(try arrow(115)))
        #expect(pairViewer.shown.view === stage)
    }
}
