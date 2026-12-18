import Foundation
import SwiftUI
import Testing
@testable import Ghostty

/// pcode's completion menu as it arrives, and where the list is laid out.
@Suite
struct PCodeCompletionTests {
    private static let cursor = CGRect(x: 100, y: 500, width: 10, height: 20)

    private func menu(items: Int = 3, dx: Int = -2, dy: Int = 1) throws -> PCodeCompletion.Menu {
        let rows = (0..<items).map { #"{"text": "/c\#($0)", "meta": "about"}"# }.joined(separator: ",")
        let json = ##"{"seq": 4, "items": [\##(rows)], "selected": 1, "offset": 0, "total": \##(items), "dx": \##(dx), "dy": \##(dy), "style": {"dim": "#808080"}}"##
        return try JSONDecoder().decode(PCodeCompletion.Menu.self, from: Data(json.utf8))
    }

    @Test func longNamesKeepTheirFileNameVisible() {
        // Tail truncation hid the file name of a deep `@` path; cut the middle instead.
        #expect(PCodeCompletionList.nameTruncation == .middle)
    }

    @Test func decodesAMenu() throws {
        let menu = try menu()
        #expect(menu.seq == 4 && menu.items.count == 3 && menu.selected == 1)
        #expect(menu.items[2].text == "/c2" && menu.items[2].meta == "about")
        #expect(menu.style?.dim == PCodeRGB(hex: "#808080"))
    }

    @Test func aMenuWithoutStyleOrSelectionDecodes() throws {
        let json = #"{"seq": 1, "items": [], "selected": null, "offset": 0, "total": 0, "dx": 0, "dy": 0}"#
        let menu = try JSONDecoder().decode(PCodeCompletion.Menu.self, from: Data(json.utf8))
        #expect(menu.selected == nil && menu.style == nil)
    }

    @Test func hangsAboveTheEditorBoxFromTheWordsStart() throws {
        let size = CGSize(width: 800, height: 600)
        let frame = PCodeCompletionLayer.frame(try menu(), cursor: Self.cursor, fonts: nil, in: size)
        // Its bottom is a margin above the box's top row, one row over the cursor's.
        #expect(frame.maxY == Self.cursor.minY - Self.cursor.height - PCodeCompletionLayer.margin)
        let rowHeight = Self.cursor.height + 2 * PCodeCompletionLayer.rowPadding
        #expect(frame.height == 3 * rowHeight + 2 * PCodeCompletionLayer.listPadding)
        // The rows' text starts under the word, two cells left of the cursor.
        let textLeft = frame.minX + PCodeCompletionLayer.textInset + PCodeCompletionLayer.listPadding
        #expect(textLeft == Self.cursor.minX - 2 * Self.cursor.width)
    }

    @Test func dropsBelowTheCursorWithoutRoomAbove() throws {
        let cursor = CGRect(x: 0, y: 40, width: 10, height: 20)
        let size = CGSize(width: 800, height: 600)
        let frame = PCodeCompletionLayer.frame(try menu(dy: 0), cursor: cursor, fonts: nil, in: size)
        #expect(frame.minY == cursor.maxY + PCodeCompletionLayer.margin)
        #expect(frame.minX == PCodeCompletionLayer.margin)
    }

    @Test func staysInsideTheView() throws {
        let size = CGSize(width: 300, height: 200)
        let cursor = CGRect(x: 290, y: 180, width: 10, height: 20)
        let frame = PCodeCompletionLayer.frame(try menu(items: 50, dy: 0), cursor: cursor, fonts: nil, in: size)
        #expect(frame.minX >= PCodeCompletionLayer.margin && frame.maxX <= size.width - PCodeCompletionLayer.margin)
        #expect(frame.minY >= PCodeCompletionLayer.margin && frame.maxY <= size.height)
    }

    @Test func dockCardLayoutPositionsEditorInPaneAndInDrawer() {
        let size = CGSize(width: 1000, height: 600)
        let full = PCodeDock.cardLayout(in: size, rows: 4, cell: 20, drawerOpen: false)
        // Full-width card inset by `bottomMargin` on left, right and bottom;
        // the 40-row editor grid sits bottom-aligned at `size.height - bottomMargin`.
        #expect(full.editorRect.minX == PCodeDock.bottomMargin)
        #expect(full.editorRect.width == size.width - 2 * PCodeDock.bottomMargin)
        #expect(full.editorRect.maxY == size.height - PCodeDock.bottomMargin)
        #expect(full.editorRect.height == PCodeDock.cardHeight(rows: PCodeDock.gridRows, cell: 20))
        #expect(full.cardTopFromBottom == PCodeDock.bottomMargin + PCodeDock.cardHeight(rows: 4, cell: 20))

        // With the /btw drawer open on the trailing side, the card narrows into the drawer.
        let inDrawer = PCodeDock.cardLayout(
            in: size, rows: 4, cell: 20, drawerOpen: true, drawerFraction: 0.45)
        let expectedOuter = PCodeDrawer.width(in: size.width, fraction: 0.45, minWidth: PCodeDrawer.dockedMinWidth) - 1
        #expect(inDrawer.editorRect.minX == size.width - expectedOuter + PCodeDock.bottomMargin)
        #expect(inDrawer.editorRect.width == expectedOuter - 2 * PCodeDock.bottomMargin)
    }

    @Test func dockCardCapsWidthAndCentersOnWidePanes() {
        let wideSize = CGSize(width: 1600, height: 600)
        let wide = PCodeDock.cardLayout(in: wideSize, rows: 4, cell: 20, drawerOpen: false)
        #expect(wide.editorRect.width == PCodeDock.maxCardWidth)
        #expect(wide.editorRect.minX == floor((wideSize.width - PCodeDock.maxCardWidth) * 0.5))

        // Odd pane width keeps `outerMinX + outerWidth + trailingInset == paneWidth`.
        let odd = PCodeDock.horizontalLayout(in: 1401, drawerOpen: false)
        #expect(odd.cardWidth == PCodeDock.maxCardWidth)
        #expect(odd.outerMinX + odd.outerWidth + odd.trailingInset == 1401)

        // Wide /btw drawer also caps the card at `maxCardWidth` and centers it inside the drawer.
        let wideDrawerSize = CGSize(width: 2000, height: 600)
        let wideDrawer = PCodeDock.cardLayout(
            in: wideDrawerSize, rows: 4, cell: 20, drawerOpen: true, drawerFraction: 0.70)
        let drawerSlot = PCodeDrawer.width(
            in: wideDrawerSize.width, fraction: 0.70, minWidth: PCodeDrawer.dockedMinWidth) - 1
        let drawerMinX = wideDrawerSize.width - drawerSlot
        let expectedOuterMinX = drawerMinX + floor((drawerSlot - (PCodeDock.maxCardWidth + 2 * PCodeDock.bottomMargin)) * 0.5)
        #expect(wideDrawer.editorRect.width == PCodeDock.maxCardWidth)
        #expect(wideDrawer.editorRect.minX == expectedOuterMinX + PCodeDock.bottomMargin)
    }

    @Test func dockFillsThePaneUntilReadyThenShowsTheCard() {
        // Before `pcode;ready`: the whole pane inside the margins, and all of it takes clicks.
        #expect(PCodeDock.editorHeight(ready: false, cell: 20, paneHeight: 600)
            == 600 - PCodeDock.topMargin - PCodeDock.bottomMargin)
        #expect(PCodeDock.visibleHeight(ready: false, rows: 4, cell: 20) == nil)
        // Once ready: the fixed grid, with clicks only on the card's rows.
        #expect(PCodeDock.editorHeight(ready: true, cell: 20, paneHeight: 600)
            == PCodeDock.cardHeight(rows: PCodeDock.gridRows, cell: 20))
        #expect(PCodeDock.visibleHeight(ready: true, rows: 4, cell: 20)
            == PCodeDock.cardHeight(rows: 4, cell: 20))
        // No cell size yet: nothing to clip by.
        #expect(PCodeDock.visibleHeight(ready: true, rows: 4, cell: 0) == nil)
        #expect(PCodeDock.editorHeight(ready: false, cell: 20, paneHeight: 4) == 0)
    }

    // MARK: Native composer adaptive completion layout

    private static func fonts(size: Double) -> PCodeCardFonts {
        PCodeCardFonts(
            typography: PCodeTypographySnapshot(
                style: .sansAndMono,
                size: size,
                weight: .regular,
                codeFamilyAvailable: false))
    }

    private static func completionRows(_ pairs: [(String, String)]) -> [PCodeComposerCompletion.Row] {
        pairs.map {
            PCodeComposerCompletion.Row(
                display: $0.0,
                meta: $0.1,
                range: NSRange(location: 0, length: 1),
                insertion: $0.0)
        }
    }

    private static var builtInCommandRows: [PCodeComposerCompletion.Row] {
        completionRows(PCodeCommandCatalog.builtInCommands.map { ($0.name, $0.description) })
    }

    @Test func narrowLargeFontCommandMenuStacksAndCapsVisibleRows() {
        // Mirrors the compact 940x650 window at 22pt with sidebar and Board open (~308pt card).
        let fonts = Self.fonts(size: 22)
        let maxWidth: CGFloat = 308
        let maxHeight = PCodeNativeSessionPaneContent.completionMaxHeight(
            paneHeight: 612, composerCardHeight: 90)
        let layout = PCodeComposerCompletionLayer.layout(
            Self.builtInCommandRows, fonts: fonts, maxWidth: maxWidth, maxHeight: maxHeight)

        #expect(layout.isStacked)
        #expect(layout.rowHeight == PCodeComposerCompletionLayer.stackedRowHeight(fonts))
        #expect(layout.rowHeight > PCodeComposerCompletionLayer.rowHeight(fonts))
        #expect(layout.visibleRows == PCodeCompletionLayer.maxStackedRows)
        #expect(layout.scrollable)
        #expect(layout.size.width == maxWidth)
        #expect(layout.size.height == CGFloat(PCodeCompletionLayer.maxStackedRows) * layout.rowHeight
            + 2 * PCodeCompletionLayer.listPadding)
        #expect(layout.size.height <= maxHeight)

        // Stacked rows give descriptions the full inner card width instead of a ~10-char sliver.
        let inset = 2 * (PCodeCompletionLayer.textInset + PCodeCompletionLayer.listPadding)
        let stackedMetaWidth = layout.size.width - inset
        let inlineMetaWidth = maxWidth - inset
            - PCodeCompletionLayer.textWidth(Self.builtInCommandRows.map(\.display), fonts: fonts)
            - PCodeCompletionLayer.columnGap
        #expect(stackedMetaWidth > inlineMetaWidth * 1.8)
    }

    @Test func wideAndDefaultCommandMenusStayInline() {
        let wideCard = PCodeNativeSessionPaneContent.maxCardWidth

        for size in [15.0, 22.0] {
            let fonts = Self.fonts(size: size)
            let layout = PCodeComposerCompletionLayer.layout(
                Self.builtInCommandRows, fonts: fonts, maxWidth: wideCard, maxHeight: 500)
            #expect(!layout.isStacked)
            #expect(layout.rowHeight == PCodeComposerCompletionLayer.rowHeight(fonts))
            #expect(layout.visibleRows == PCodeCompletionLayer.maxRows)
            #expect(layout.scrollable)
            #expect(layout.size.width <= wideCard)
        }

        // At default 15pt, a 320pt card still fits a useful inline description beside built-in commands.
        let defaultFonts = Self.fonts(size: 15)
        let medium = PCodeComposerCompletionLayer.layout(
            Self.builtInCommandRows, fonts: defaultFonts, maxWidth: 320, maxHeight: 400)
        #expect(!medium.isStacked)

        // When narrowed further at 15pt (or crowded by a long command name), it adapts to stacked.
        let cramped = PCodeComposerCompletionLayer.layout(
            Self.builtInCommandRows, fonts: defaultFonts, maxWidth: 230, maxHeight: 400)
        #expect(cramped.isStacked)
        #expect(cramped.visibleRows == PCodeCompletionLayer.maxStackedRows)
    }

    @Test func shortDescriptionsThatFitInlineNeverStack() {
        let fonts = Self.fonts(size: 22)
        let rows = Self.completionRows([
            ("/on", "Enable"),
            ("/off", "Disable"),
        ])
        let layout = PCodeComposerCompletionLayer.layout(rows, fonts: fonts, maxWidth: 240, maxHeight: 300)

        #expect(!layout.isStacked)
        #expect(layout.visibleRows == 2)
        #expect(!layout.scrollable)
        #expect(layout.size.width <= 240)
    }

    @Test func fileAndModelCompletionsWithoutDescriptionsNeverStack() {
        let fonts = Self.fonts(size: 22)
        let files = Self.completionRows((0..<15).map { index in
            ("app/macos/PCode/PCodeComposerView\(index).swift", "")
        })
        let fileLayout = PCodeComposerCompletionLayer.layout(files, fonts: fonts, maxWidth: 220, maxHeight: 420)
        #expect(!fileLayout.isStacked)
        #expect(fileLayout.rowHeight == PCodeComposerCompletionLayer.rowHeight(fonts))
        #expect(fileLayout.visibleRows == PCodeCompletionLayer.maxRows)
        #expect(fileLayout.scrollable)
        #expect(fileLayout.size.width == 220)

        let models = Self.completionRows([
            ("anthropic:claude-opus-4-6", ""),
            ("openai:gpt-5.4", ""),
            ("+high", ""),
        ])
        let modelLayout = PCodeComposerCompletionLayer.layout(models, fonts: fonts, maxWidth: 220, maxHeight: 420)
        #expect(!modelLayout.isStacked)
        #expect(modelLayout.visibleRows == 3)
        #expect(!modelLayout.scrollable)
    }

    @Test func btwSideChatAdaptsToDrawerWidthFontSizeAndVerticalRoom() {
        let btwRows = Self.completionRows(
            PCodeCommandCatalog.btw(hasThread: true).commands.map { ($0.name, $0.description) })
        // Minimum side-chat card (340pt) leaves 320pt for the mini-composer input box.
        let minDrawerInputWidth = PCodeBtwSideChatLayout.minCardWidth - 20

        let defaultLayout = PCodeComposerCompletionLayer.layout(
            btwRows,
            fonts: Self.fonts(size: 15),
            maxWidth: minDrawerInputWidth,
            maxHeight: PCodeBtwSideChatLayout.completionMaxHeight(transcriptHeight: 440))
        #expect(!defaultLayout.isStacked)
        #expect(defaultLayout.visibleRows == btwRows.count)
        #expect(!defaultLayout.scrollable)

        let largeFonts = Self.fonts(size: 22)
        let tallLargeLayout = PCodeComposerCompletionLayer.layout(
            btwRows,
            fonts: largeFonts,
            maxWidth: minDrawerInputWidth,
            maxHeight: PCodeBtwSideChatLayout.completionMaxHeight(transcriptHeight: 460))
        #expect(tallLargeLayout.isStacked)
        #expect(tallLargeLayout.visibleRows == btwRows.count)
        #expect(!tallLargeLayout.scrollable)

        // A shorter side-chat card clamps the menu below the header and enables scrolling.
        let shortMaxHeight = PCodeBtwSideChatLayout.completionMaxHeight(transcriptHeight: 190)
        let shortLargeLayout = PCodeComposerCompletionLayer.layout(
            btwRows,
            fonts: largeFonts,
            maxWidth: minDrawerInputWidth,
            maxHeight: shortMaxHeight)
        #expect(shortLargeLayout.isStacked)
        #expect(shortLargeLayout.visibleRows < btwRows.count)
        #expect(shortLargeLayout.visibleRows >= 1)
        #expect(shortLargeLayout.size.height <= shortMaxHeight)
        #expect(shortLargeLayout.scrollable)
    }

    @Test func verticalConstraintsClampHeightAndHandleEdgeCases() {
        let fonts = Self.fonts(size: 22)
        let shortMaxHeight = PCodeNativeSessionPaneContent.completionMaxHeight(
            paneHeight: 300, composerCardHeight: 96)
        let stacked = PCodeComposerCompletionLayer.layout(
            Self.builtInCommandRows, fonts: fonts, maxWidth: 300, maxHeight: shortMaxHeight)
        #expect(stacked.isStacked)
        #expect(stacked.visibleRows < PCodeCompletionLayer.maxStackedRows)
        #expect(stacked.size.height <= shortMaxHeight)
        #expect(stacked.scrollable)

        // Extreme short pane smaller than one row never exceeds maxHeight.
        let tiny = PCodeComposerCompletionLayer.layout(
            Self.builtInCommandRows, fonts: fonts, maxWidth: 300, maxHeight: 30)
        #expect(tiny.size.height <= 30)
        #expect(tiny.size.height >= 0)
        #expect(tiny.scrollable)

        // Empty list produces a zero-sized non-scrollable layout.
        let empty = PCodeComposerCompletionLayer.layout([], fonts: fonts, maxWidth: 300, maxHeight: 300)
        #expect(empty.size == .zero && empty.visibleRows == 0 && !empty.scrollable)
    }
}
