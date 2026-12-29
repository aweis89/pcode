import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

/// pcode's completion menu as it arrives, and where the list is laid out.
@Suite
struct CompletionTests {
    private static let cursor = CGRect(x: 100, y: 500, width: 10, height: 20)

    private func menu(items: Int = 3, dx: Int = -2, dy: Int = 1) throws -> CompletionPopup.Menu {
        let rows = (0..<items).map { #"{"text": "/c\#($0)", "meta": "about"}"# }.joined(separator: ",")
        let json = ##"{"seq": 4, "items": [\##(rows)], "selected": 1, "offset": 0, "total": \##(items), "dx": \##(dx), "dy": \##(dy), "style": {"dim": "#808080"}}"##
        return try JSONDecoder().decode(CompletionPopup.Menu.self, from: Data(json.utf8))
    }

    @Test func longNamesKeepTheirFileNameVisible() {
        // Tail truncation hid the file name of a deep `@` path; cut the middle instead.
        #expect(CompletionList.nameTruncation == .middle)
    }

    @Test func decodesAMenu() throws {
        let menu = try menu()
        #expect(menu.seq == 4 && menu.items.count == 3 && menu.selected == 1)
        #expect(menu.items[2].text == "/c2" && menu.items[2].meta == "about")
        #expect(menu.style?.dim == ThemeRGB(hex: "#808080"))
    }

    @Test func aMenuWithoutStyleOrSelectionDecodes() throws {
        let json = #"{"seq": 1, "items": [], "selected": null, "offset": 0, "total": 0, "dx": 0, "dy": 0}"#
        let menu = try JSONDecoder().decode(CompletionPopup.Menu.self, from: Data(json.utf8))
        #expect(menu.selected == nil && menu.style == nil)
    }

    @Test func hangsAboveTheEditorBoxFromTheWordsStart() throws {
        let size = CGSize(width: 800, height: 600)
        let frame = CompletionLayer.frame(try menu(), cursor: Self.cursor, fonts: nil, in: size)
        // Its bottom is a margin above the box's top row, one row over the cursor's.
        #expect(frame.maxY == Self.cursor.minY - Self.cursor.height - CompletionLayer.margin)
        let rowHeight = Self.cursor.height + 2 * CompletionLayer.rowPadding
        #expect(frame.height == 3 * rowHeight + 2 * CompletionLayer.listPadding
            + CompletionLayer.footerHeight(fonts: nil))
        // The rows' text starts under the word, two cells left of the cursor.
        let textLeft = frame.minX + CompletionLayer.textInset + CompletionLayer.listPadding
        #expect(textLeft == Self.cursor.minX - 2 * Self.cursor.width)
    }

    @Test func dropsBelowTheCursorWithoutRoomAbove() throws {
        let cursor = CGRect(x: 0, y: 40, width: 10, height: 20)
        let size = CGSize(width: 800, height: 600)
        let frame = CompletionLayer.frame(try menu(dy: 0), cursor: cursor, fonts: nil, in: size)
        #expect(frame.minY == cursor.maxY + CompletionLayer.margin)
        #expect(frame.minX == CompletionLayer.margin)
    }

    @Test func staysInsideTheView() throws {
        let size = CGSize(width: 300, height: 200)
        let cursor = CGRect(x: 290, y: 180, width: 10, height: 20)
        let frame = CompletionLayer.frame(try menu(items: 50, dy: 0), cursor: cursor, fonts: nil, in: size)
        #expect(frame.minX >= CompletionLayer.margin && frame.maxX <= size.width - CompletionLayer.margin)
        #expect(frame.minY >= CompletionLayer.margin && frame.maxY <= size.height)
    }

    // MARK: Native composer adaptive completion layout

    private static func fonts(size: Double) -> CardFonts {
        CardFonts(
            typography: TypographySnapshot(
                style: .sansAndMono,
                size: size,
                weight: .regular,
                codeFamilyAvailable: false))
    }

    private static func completionRows(_ pairs: [(String, String)]) -> [ComposerCompletion.Row] {
        pairs.map {
            ComposerCompletion.Row(
                display: $0.0,
                meta: $0.1,
                range: NSRange(location: 0, length: 1),
                insertion: $0.0)
        }
    }

    private static var builtInCommandRows: [ComposerCompletion.Row] {
        completionRows(CommandCatalog.builtInCommands.map { ($0.name, $0.description) })
    }

    @Test func narrowLargeFontCommandMenuStacksAndCapsVisibleRows() {
        // Mirrors the compact 940x650 window at 22pt with sidebar and Board open (~308pt card).
        let fonts = Self.fonts(size: 22)
        let maxWidth: CGFloat = 308
        let maxHeight = NativeSessionPaneContent.completionMaxHeight(
            paneHeight: 612, composerCardHeight: 90)
        let layout = ComposerCompletionLayer.layout(
            Self.builtInCommandRows, fonts: fonts, maxWidth: maxWidth, maxHeight: maxHeight)

        #expect(layout.isStacked)
        #expect(layout.rowHeight == ComposerCompletionLayer.stackedRowHeight(fonts))
        #expect(layout.rowHeight > ComposerCompletionLayer.rowHeight(fonts))
        #expect(layout.visibleRows == CompletionLayer.maxStackedRows)
        #expect(layout.scrollable)
        #expect(layout.showsFooter)
        #expect(layout.size.width == maxWidth)
        #expect(layout.size.height == CGFloat(CompletionLayer.maxStackedRows) * layout.rowHeight
            + 2 * CompletionLayer.listPadding + CompletionLayer.footerHeight(fonts: fonts))
        #expect(layout.size.height <= maxHeight)

        // Stacked rows give descriptions the full inner card width instead of a ~10-char sliver.
        let inset = 2 * (CompletionLayer.textInset + CompletionLayer.listPadding)
        let stackedMetaWidth = layout.size.width - inset
        let inlineMetaWidth = maxWidth - inset
            - CompletionLayer.textWidth(Self.builtInCommandRows.map(\.display), fonts: fonts)
            - CompletionLayer.columnGap
        #expect(stackedMetaWidth > inlineMetaWidth * 1.8)
    }

    @Test func wideAndDefaultCommandMenusStayInline() {
        let wideCard = NativeSessionPaneContent.minFullCardWidth

        for size in [15.0, 22.0] {
            let fonts = Self.fonts(size: size)
            let layout = ComposerCompletionLayer.layout(
                Self.builtInCommandRows, fonts: fonts, maxWidth: wideCard, maxHeight: 500)
            #expect(!layout.isStacked)
            #expect(layout.rowHeight == ComposerCompletionLayer.rowHeight(fonts))
            #expect(layout.visibleRows == CompletionLayer.maxRows)
            #expect(layout.scrollable)
            #expect(layout.size.width <= wideCard)
        }

        // At 15pt, a 320pt card still fits a useful inline description beside built-in commands.
        let defaultFonts = Self.fonts(size: 15)
        let medium = ComposerCompletionLayer.layout(
            Self.builtInCommandRows, fonts: defaultFonts, maxWidth: 320, maxHeight: 400)
        #expect(!medium.isStacked)

        // When narrowed further at 15pt (or crowded by a long command name), it adapts to stacked.
        let cramped = ComposerCompletionLayer.layout(
            Self.builtInCommandRows, fonts: defaultFonts, maxWidth: 230, maxHeight: 400)
        #expect(cramped.isStacked)
        #expect(cramped.visibleRows == CompletionLayer.maxStackedRows)
    }

    @Test func shortDescriptionsThatFitInlineNeverStack() {
        let fonts = Self.fonts(size: 22)
        let rows = Self.completionRows([
            ("/on", "Enable"),
            ("/off", "Disable"),
        ])
        let layout = ComposerCompletionLayer.layout(rows, fonts: fonts, maxWidth: 240, maxHeight: 300)

        #expect(!layout.isStacked)
        #expect(layout.visibleRows == 2)
        #expect(!layout.scrollable)
        #expect(layout.size.width <= 240)
    }

    @Test func fileAndModelCompletionsWithoutDescriptionsNeverStack() {
        let fonts = Self.fonts(size: 22)
        let files = Self.completionRows((0..<15).map { index in
            ("app/macos/Sources/PCodeComposerView\(index).swift", "")
        })
        let fileLayout = ComposerCompletionLayer.layout(files, fonts: fonts, maxWidth: 220, maxHeight: 420)
        #expect(!fileLayout.isStacked)
        #expect(fileLayout.rowHeight == ComposerCompletionLayer.rowHeight(fonts))
        #expect(fileLayout.visibleRows == CompletionLayer.maxRows)
        #expect(fileLayout.scrollable)
        #expect(fileLayout.size.width == 220)

        let models = Self.completionRows([
            ("anthropic:claude-opus-4-6", ""),
            ("openai:gpt-5.4", ""),
            ("+high", ""),
        ])
        let modelLayout = ComposerCompletionLayer.layout(models, fonts: fonts, maxWidth: 220, maxHeight: 420)
        #expect(!modelLayout.isStacked)
        #expect(modelLayout.visibleRows == 3)
        #expect(!modelLayout.scrollable)
    }

    @Test func btwSideChatAdaptsToDrawerWidthFontSizeAndVerticalRoom() {
        let btwRows = Self.completionRows(
            CommandCatalog.btw(hasThread: true).commands.map { ($0.name, $0.description) })
        // Minimum side-chat card (340pt) leaves 308pt for its composer.
        let minDrawerInputWidth = BtwSideChatLayout.minCardWidth - 2 * NativeSessionPaneContent.horizontalPadding

        let defaultLayout = ComposerCompletionLayer.layout(
            btwRows,
            fonts: Self.fonts(size: 15),
            maxWidth: minDrawerInputWidth,
            maxHeight: BtwSideChatLayout.completionMaxHeight(transcriptHeight: 440))
        #expect(!defaultLayout.isStacked)
        #expect(defaultLayout.visibleRows == btwRows.count)
        #expect(!defaultLayout.scrollable)

        let largeFonts = Self.fonts(size: 22)
        let tallLargeLayout = ComposerCompletionLayer.layout(
            btwRows,
            fonts: largeFonts,
            maxWidth: minDrawerInputWidth,
            maxHeight: BtwSideChatLayout.completionMaxHeight(transcriptHeight: 460))
        #expect(tallLargeLayout.isStacked)
        #expect(tallLargeLayout.visibleRows == btwRows.count)
        #expect(!tallLargeLayout.scrollable)

        // A shorter side-chat card clamps the menu below the header and enables scrolling.
        let shortMaxHeight = BtwSideChatLayout.completionMaxHeight(transcriptHeight: 190)
        let shortLargeLayout = ComposerCompletionLayer.layout(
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
        let shortMaxHeight = NativeSessionPaneContent.completionMaxHeight(
            paneHeight: 300, composerCardHeight: 96)
        let stacked = ComposerCompletionLayer.layout(
            Self.builtInCommandRows, fonts: fonts, maxWidth: 300, maxHeight: shortMaxHeight)
        #expect(stacked.isStacked)
        #expect(stacked.visibleRows < CompletionLayer.maxStackedRows)
        #expect(stacked.size.height <= shortMaxHeight)
        #expect(stacked.scrollable)

        // Extreme short pane smaller than one row never exceeds maxHeight.
        let tiny = ComposerCompletionLayer.layout(
            Self.builtInCommandRows, fonts: fonts, maxWidth: 300, maxHeight: 30)
        #expect(tiny.size.height <= 30)
        #expect(tiny.size.height >= 0)
        #expect(tiny.scrollable)
        #expect(!tiny.showsFooter)

        // Empty list produces a zero-sized non-scrollable layout.
        let empty = ComposerCompletionLayer.layout([], fonts: fonts, maxWidth: 300, maxHeight: 300)
        #expect(empty.size == .zero && empty.visibleRows == 0 && !empty.scrollable && !empty.showsFooter)
    }

    @Test func completionPopupIncludesKeyboardHintFooterAndAdaptsWidth() {
        let primary = CompletionList.keyboardHintForms.first ?? ""
        #expect(primary.contains("↑↓"))
        #expect(primary.contains("↵"))
        #expect(primary.contains("Tab"))
        #expect(primary.contains("Esc"))
        #expect(CompletionList.keyboardHintForms.count >= 2)

        let fonts = Self.fonts(size: 15)
        let rows = Self.completionRows([("/help", "Show available commands")])
        let layout = ComposerCompletionLayer.layout(rows, fonts: fonts, maxWidth: 420, maxHeight: 300)
        #expect(layout.showsFooter)
        #expect(layout.size.height == layout.rowHeight + 2 * CompletionLayer.listPadding
            + CompletionLayer.footerHeight(fonts: fonts))
    }

    @Test @MainActor func nativeCompletionAnchorAccountsForLeadingButtonOffset() throws {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(
            directory: dir, resumeSessionID: nil, launchHostID: "deadbeef",
            existingHostID: "deadbeef", history: PromptHistory(drafts: nil))
        defer { session.stop() }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 120),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let editor = session.editor
        editor.frame = NSRect(x: 0, y: 0, width: 420, height: 44)
        window.contentView = editor
        editor.layoutSubtreeIfNeeded()

        session.replaceText(with: "/h")
        editor.layoutSubtreeIfNeeded()
        session.completion.update(text: "/h", caret: 2)
        #expect(!session.completion.rows.isEmpty)

        let unoffset = try #require(session.menuAnchorX(leadingOffset: 0))
        let classicLeadingOffset: CGFloat = ComposerStyle.classic.buttonInsets.leading + 22
        let shifted = try #require(session.menuAnchorX(leadingOffset: classicLeadingOffset))
        #expect(abs((shifted - unoffset) - classicLeadingOffset) <= 0.5)

        // Popup X aligns the list's row text over the anchored token and clamps to card bounds.
        let cardWidth: CGFloat = 220
        let maxWidth: CGFloat = 460
        let inset = CompletionLayer.textInset + CompletionLayer.listPadding
        #expect(ComposerCompletionLayer.popupX(anchorX: shifted, cardWidth: cardWidth, maxWidth: maxWidth)
            == shifted - inset)
        #expect(ComposerCompletionLayer.popupX(anchorX: 4, cardWidth: cardWidth, maxWidth: maxWidth) == 0)
        #expect(ComposerCompletionLayer.popupX(anchorX: 440, cardWidth: cardWidth, maxWidth: maxWidth)
            == maxWidth - cardWidth)
    }
}
