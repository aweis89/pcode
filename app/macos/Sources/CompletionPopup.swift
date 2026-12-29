import AppKit
import GhosttyKit
import SwiftUI

/// pcode's editor completion menu (`/` commands, `@` files), drawn natively
/// over the terminal instead of in its grid (`pcode.native_completions`).
///
/// Display only: the list never takes the keyboard. pcode keeps every key
/// (typing, arrows, Tab, Enter, Escape) and runs its completers itself; it
/// only tells us what its menu holds after each redraw. APCs (protocol 3):
///
/// - `pcode;popup?` is answered `pcode;popup;4` in Zig (`stream_handler.zig`).
/// - `pcode;complete;<token>`, from the terminal: connect to
///   `~/.local/state/pcode/popups/<token>.sock` and say `pcode-complete 1\n`.
///   One per pcode session; a new one replaces it.
///
/// Then newline-delimited JSON: pcode sends the menu to show (`Menu`) or
/// `{"hide": true}`, and we send `{"accept": <row>, "seq": <menu's seq>}`
/// when a row is clicked. pcode closing the socket hides the list.
final class CompletionPopup: ObservableObject {
    struct Item: Decodable {
        let text: String
        let meta: String
    }

    struct Menu: Decodable {
        let seq: Int
        let items: [Item]
        /// Into `items`, which are `total` completions' window from `offset`.
        let selected: Int?
        let offset: Int
        let total: Int
        /// The completed word's start, in cells from the cursor (zero or less).
        let dx: Int
        /// Rows from the editor box's top down to the cursor's row.
        let dy: Int
        let style: PickStyle?
    }

    static let hello = Data("pcode-complete 1\n".utf8)

    /// The menu on show, or nil while hidden.
    @Published private(set) var menu: Menu?

    weak var surfaceView: Ghostty.SurfaceView?
    private var connection: TerminalPicker.Connection?
    private var themeCache: (config: Ghostty.Config, style: PickStyle?, palette: CardPalette)?

    init(surfaceView: Ghostty.SurfaceView) {
        self.surfaceView = surfaceView
    }

    /// From pcode in the terminal this list belongs to.
    func handle(_ payload: String) {
        let parts = payload.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, parts[0] == "complete", PCode.valid(parts[1], length: 16...16, hex: true)
        else { return }
        start(token: parts[1])
    }

    private func start(token: String) {
        stop()
        let connection = TerminalPicker.Connection(hello: Self.hello)
        self.connection = connection
        connection.start(
            path: PCode.statePath("popups/\(token).sock"),
            onLine: { [weak self, weak connection] line in
                guard let self, let connection, self.connection === connection else { return }
                self.receive(line)
            },
            onClosed: { [weak self, weak connection] in
                guard let self, let connection, self.connection === connection else { return }
                self.stop()
            })
    }

    func stop() {
        connection?.close()
        connection = nil
        menu = nil
    }

    private func receive(_ line: Data) {
        if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
           object["hide"] as? Bool == true {
            menu = nil
            return
        }
        // A menu we cannot read (a newer pcode) is hidden rather than half shown.
        menu = try? JSONDecoder().decode(Menu.self, from: line)
        guard menu != nil else { return }
        // The cursor is read as the list is laid out, but pcode's frame comes
        // over the pty, parsed on another thread, and may land just after this
        // menu: place the list again a frame later.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.replaceDelay) { [weak self] in
            guard let self, self.menu != nil else { return }
            self.objectWillChange.send()
        }
    }

    static let replaceDelay: TimeInterval = 0.03

    /// A row was clicked: pcode takes it, as Enter on it would.
    func accept(_ row: Int) {
        restoreFocus()
        guard let menu, let connection, menu.items.indices.contains(row),
              let data = try? JSONSerialization.data(withJSONObject: ["accept": row, "seq": menu.seq])
        else { return }
        connection.send(data + Data([0x0A]))
    }

    /// A click anywhere on the list must leave the keyboard with pcode's terminal.
    func restoreFocus() {
        if let editor = editorSurface, editor.window?.firstResponder !== editor {
            Ghostty.moveFocus(to: editor)
        }
    }

    private var editorSurface: Ghostty.SurfaceView? {
        surfaceView
    }

    /// The card's colors for this menu: the terminal's, with pcode's style on top.
    func style(config: Ghostty.Config) -> CardStyle {
        let style = menu?.style
        let fonts = CardFonts.current
        if let cache = themeCache, cache.config === config, cache.style == style {
            return CardStyle(palette: cache.palette, fonts: fonts)
        }
        let palette = CardPalette(
            base: PickTheme.Base(config), border: ThemeRGB(config.splitDividerColor), style: style)
        themeCache = (config, style, palette)
        return CardStyle(palette: palette, fonts: fonts)
    }

    /// The cursor's cell in the terminal's view, top-left origin, in points.
    func cursorCell() -> CGRect? {
        surfaceView?.pcodeCursorCell
    }
}

/// Anchored spring pop-in/out transition for completion menus (`/` commands, `@` files).
typealias CompletionPopupTransition = AnchoredPopoverTransition

/// The rows of a completion menu, shared by the terminal editor's list
/// (`CompletionLayer`) and the native composer's (`ComposerCompletionLayer`):
/// the floating card's compact variant, with no header and dense rows whose
/// descriptions sit quieter than the names so the names scan.
struct CompletionList: View {
    enum RowStyle: Equatable {
        /// Name and description side by side, with names aligned to `textWidth` when any row has a description.
        case inline(textWidth: CGFloat)
        /// Name over description, each using the full row width when inline would squeeze descriptions short.
        case stacked
    }

    let rows: [(text: String, meta: String)]
    let selected: Int?
    /// Changes whenever the list does, to scroll the selection back into view.
    let revision: Int
    let rowHeight: CGFloat
    let rowStyle: RowStyle
    /// Show native scroll indicators when the list has more rows than fit in view.
    var showsScrollIndicators = false
    /// Show the compact keyboard hint footer strip at the bottom of the popup.
    var showsFooter = true
    let onAccept: (Int) -> Void

    /// Names cut in the middle, so a long `@` path keeps its file name and extension
    /// (`src/deep/a_very…_purposes.txt`), which is what tells sibling files apart.
    static let nameTruncation: Text.TruncationMode = .middle

    /// Keyboard hints from widest to most compact so narrow completion cards never clip.
    static let keyboardHintForms: [String] = [
        "↑↓ Move · ↵ / Tab Insert · Esc Close",
        "↑↓ · ↵ / Tab Insert · Esc Close",
        "↵ / Tab Insert · Esc Close",
        "↵ / Tab · Esc",
    ]

    @State private var hovered: Int?
    @State private var pointer = CardPointer()
    @Namespace private var selectionNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let hasMeta = rows.contains { !$0.meta.isEmpty }
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { index, item in
                            row(item, chosen: index == selected, hovered: hovered == index, alignColumns: hasMeta)
                                .frame(height: rowHeight)
                                .id(index)
                                .onTapGesture { onAccept(index) }
                                .onContinuousHover { phase in
                                    switch phase {
                                    case .active:
                                        guard pointer.moved(to: NSEvent.mouseLocation) else { return }
                                        if hovered != index { hovered = index }
                                    case .ended:
                                        if hovered == index { hovered = nil }
                                    }
                                }
                                // The whole description, where the column cuts it short.
                                .help(item.meta)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(CardAccessibility.label(item.text, item.meta))
                                .accessibilityAddTraits(index == selected ? [.isButton, .isSelected] : .isButton)
                                .accessibilityAction { onAccept(index) }
                        }
                    }
                    .padding(CompletionLayer.listPadding)
                    .animation(
                        Motion.selectionGlide(reduceMotion: reduceMotion),
                        value: selected)
                }
                .scrollIndicators(showsScrollIndicators ? .automatic : .never)
                .onAppear {
                    pointer.reset(to: NSEvent.mouseLocation)
                    proxy.scrollTo(selected ?? 0)
                }
                // Keep the selected row in view; with none (a fresh or refiltered list), show the top.
                .onChange(of: revision) {
                    hovered = nil
                    pointer.reset(to: NSEvent.mouseLocation)
                    proxy.scrollTo(selected ?? 0)
                }
                .onChange(of: rowStyle) { proxy.scrollTo(selected ?? 0) }
                .onChange(of: selected) {
                    proxy.scrollTo(selected ?? 0)
                    if let selected, rows.indices.contains(selected) {
                        CardAccessibility.announceHighlight(
                            CardAccessibility.label(rows[selected].text, rows[selected].meta))
                    }
                }
            }
            .frame(maxHeight: .infinity)
            if showsFooter {
                hintFooter
            }
        }
    }

    private var hintFooter: some View {
        VStack(spacing: 0) {
            CardDivider()
            ViewThatFits(in: .horizontal) {
                ForEach(Self.keyboardHintForms, id: \.self) { form in
                    Text(form)
                        .cardFont(.caption)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Text(Self.keyboardHintForms.last ?? "")
                    .cardFont(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, CompletionLayer.listPadding + CompletionLayer.textInset)
            .padding(.vertical, CompletionLayer.footerVerticalPadding)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Up or down to move, Return or Tab to insert, Escape to close")
    }

    private func row(
        _ item: (text: String, meta: String),
        chosen: Bool,
        hovered: Bool,
        alignColumns: Bool
    ) -> some View {
        CardRow(
            highlighted: chosen,
            horizontalPadding: CompletionLayer.textInset,
            verticalPadding: 0,
            namespace: selectionNamespace
        ) {
            switch rowStyle {
            case .inline(let textWidth):
                HStack(spacing: CompletionLayer.columnGap) {
                    if alignColumns {
                        Text(item.text)
                            .cardFont(.body, weight: .medium)
                            .lineLimit(1)
                            .truncationMode(Self.nameTruncation)
                            .frame(width: textWidth, alignment: .leading)
                        if !item.meta.isEmpty {
                            Text(item.meta)
                                .cardFont(.detail)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    } else {
                        Text(item.text)
                            .cardFont(.body, weight: .medium)
                            .lineLimit(1)
                            .truncationMode(Self.nameTruncation)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxHeight: .infinity)
            case .stacked:
                VStack(alignment: .leading, spacing: CompletionLayer.stackedLineSpacing) {
                    Text(item.text)
                        .cardFont(.body, weight: .medium)
                        .lineLimit(1)
                        .truncationMode(Self.nameTruncation)
                    if !item.meta.isEmpty {
                        Text(item.meta)
                            .cardFont(.detail)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .background {
            if hovered && !chosen {
                RoundedRectangle(cornerRadius: FloatingCard.rowRadius, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            }
        }
    }
}

/// The completion list, hung over pcode's editor box from where the word
/// being completed starts; below the cursor if there is no room above.
struct CompletionLayer: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var completion: CompletionPopup
    @ObservedObject private var typography = Typography.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let maxRows = 10
    /// Stacked rows carry two lines each, so cap visible rows lower to keep the card compact.
    static let maxStackedRows = 6
    /// From the editor box, and from the pane's edges.
    static let margin: CGFloat = FloatingCard.gap
    static let rowPadding: CGFloat = 3
    static let stackedRowPadding: CGFloat = FloatingCard.rowVerticalPadding
    static let stackedLineSpacing: CGFloat = 2
    static let listPadding: CGFloat = FloatingCard.listPadding
    static let textInset: CGFloat = FloatingCard.rowHorizontalPadding
    static let footerVerticalPadding: CGFloat = 4
    static let columnGap: CGFloat = 14
    static let cornerRadius: CGFloat = FloatingCard.cornerRadius
    static let minCardWidth: CGFloat = 160
    /// Columns a row's text and meta may take before they are cut.
    static let maxTextColumns = 48
    static let maxMetaColumns = 56
    /// Minimum description columns that must fit beside the name column before switching to stacked rows.
    static let minInlineMetaColumns = 24

    static func visibilityAnimation(isOpen: Bool, reduceMotion: Bool) -> Animation {
        Motion.popover(isOpen: isOpen, reduceMotion: reduceMotion)
    }

    static func resizeAnimation(reduceMotion: Bool) -> Animation? {
        Motion.popoverResize(reduceMotion: reduceMotion)
    }

    /// The layer's coordinate size: the full pane unless the Ghostty inspector
    /// splits the surface view horizontally inside `InspectableSurface`.
    static func layerSize(_ geometry: CGSize, surface: Ghostty.SurfaceView?) -> CGSize {
        guard let surface, surface.inspectorVisible,
              surface.bounds.width > 0, surface.bounds.height > 0
        else { return geometry }
        return CGSize(
            width: min(geometry.width, surface.bounds.width),
            height: min(geometry.height, surface.bounds.height))
    }

    var body: some View {
        GeometryReader { geometry in
            let size = Self.layerSize(geometry.size, surface: completion.surfaceView)
            let activeMenu = completion.menu.flatMap { $0.items.isEmpty ? nil : $0 }
            let activeCursor = activeMenu != nil ? completion.cursorCell() : nil
            let isOpen = activeMenu != nil && activeCursor != nil
            Color.clear
                .frame(width: 0, height: 0)
                .overlay(alignment: .topLeading) {
                    if let menu = activeMenu, let cursor = activeCursor {
                        // Read so a typography change redraws; the fonts themselves are cached.
                        let _ = typography.snapshot
                        let style = completion.style(config: ghostty.config)
                        let frame = Self.frame(menu, cursor: cursor, fonts: style.fonts, in: size)
                        let isAbove = frame.maxY <= cursor.minY + 1
                        let rowH = Self.rowHeight(cursor: cursor)
                        let showsFooter = frame.height >= rowH + 2 * Self.listPadding + Self.footerHeight(fonts: style.fonts)
                        list(menu, rowHeight: rowH,
                             textWidth: Self.textWidth(menu.items.map(\.text), fonts: style.fonts, cursor: cursor),
                             showsFooter: showsFooter)
                            .frame(width: frame.width, height: frame.height)
                            .pcodeCardSurface(style)
                            .simultaneousGesture(TapGesture().onEnded { completion.restoreFocus() })
                            // Not alignment guides: SwiftUI drops them on content
                            // inside an `if`, leaving the list at the pane's corner.
                            .offset(x: frame.minX, y: frame.minY)
                            .animation(Self.resizeAnimation(reduceMotion: reduceMotion), value: frame)
                            .transition(CompletionPopupTransition(
                                anchor: Self.anchor(
                                    CGPoint(x: frame.minX, y: isAbove ? frame.maxY : frame.minY),
                                    in: frame.size),
                                upward: isAbove,
                                reduceMotion: reduceMotion))
                    }
                }
                .animation(Self.visibilityAnimation(isOpen: isOpen, reduceMotion: reduceMotion), value: isOpen)
        }
    }

    private func list(_ menu: CompletionPopup.Menu, rowHeight: CGFloat,
                      textWidth: CGFloat, showsFooter: Bool) -> some View
    {
        CompletionList(
            rows: menu.items.map { ($0.text, $0.meta) },
            selected: menu.selected,
            revision: menu.seq,
            rowHeight: rowHeight,
            rowStyle: .inline(textWidth: textWidth),
            showsFooter: showsFooter,
            onAccept: { completion.accept($0) })
    }

    /// The widest of `texts` in characters, up to `max`.
    static func columns(_ texts: [String], max limit: Int) -> CGFloat {
        CGFloat(min(texts.map(\.count).max() ?? 0, limit))
    }

    /// The name column: as wide as the longest name, near enough, without measuring text.
    static func textWidth(_ texts: [String], fonts: CardFonts?, cursor: CGRect? = nil) -> CGFloat {
        ceil(columns(texts, max: maxTextColumns) * (fonts?.bodyAdvance ?? cursor?.width ?? 8))
    }

    /// The card's width for these rows: names, then descriptions, plus insets.
    static func width(texts: [String], metas: [String], fonts: CardFonts?, cursor: CGRect? = nil) -> CGFloat {
        let text = textWidth(texts, fonts: fonts, cursor: cursor)
        let metaColumns = columns(metas, max: maxMetaColumns)
        let metaAdvance = fonts?.detailAdvance ?? (cursor?.width ?? 8) * PickFonts.smallScale
        let meta = metaColumns > 0 ? columnGap + ceil(metaColumns * metaAdvance) : 0
        return max(text + meta + 2 * (textInset + listPadding) + 4, minCardWidth)
    }

    /// The card's width for stacked rows: whichever of the name or description line is wider, plus insets.
    static func stackedWidth(texts: [String], metas: [String], fonts: CardFonts) -> CGFloat {
        let text = textWidth(texts, fonts: fonts)
        let meta = ceil(columns(metas, max: maxMetaColumns) * fonts.detailAdvance)
        return max(max(text, meta) + 2 * (textInset + listPadding) + 4, minCardWidth)
    }

    /// `point`, in the coordinates the list is offset in, as a unit point of the
    /// list's unoffset frame of `size`: a scale anchored there grows from that
    /// spot on screen, since `.offset` moves the drawing but not the frame.
    static func anchor(_ point: CGPoint, in size: CGSize) -> UnitPoint {
        UnitPoint(
            x: size.width > 0 ? point.x / size.width : 0,
            y: size.height > 0 ? point.y / size.height : 0)
    }

    static func rowHeight(cursor: CGRect) -> CGFloat {
        cursor.height + 2 * rowPadding
    }

    /// Compact keyboard hint footer height: a 1pt hairline plus one caption line and vertical padding.
    static func footerHeight(fonts: CardFonts?) -> CGFloat {
        let lineHeight = fonts.map { ceil(NSLayoutManager().defaultLineHeight(for: $0.nsFont(.caption))) } ?? 13
        return 1 + lineHeight + 2 * footerVerticalPadding
    }

    /// Where the list goes in a view of `size`: above the editor box, starting
    /// under the completed word's first cell, kept inside the view.
    static func frame(_ menu: CompletionPopup.Menu, cursor: CGRect, fonts: CardFonts?, in size: CGSize) -> CGRect {
        let width = min(
            Self.width(texts: menu.items.map(\.text), metas: menu.items.map(\.meta), fonts: fonts, cursor: cursor),
            size.width - 2 * margin)
        let rowH = rowHeight(cursor: cursor)
        let footerH = Self.footerHeight(fonts: fonts)
        let left = cursor.minX + CGFloat(menu.dx) * cursor.width - textInset - listPadding
        let x = min(max(left, margin), size.width - width - margin)
        // Above the editor box's top row, else below the cursor's.
        let above = cursor.minY - CGFloat(menu.dy) * cursor.height - margin
        let below = cursor.maxY + margin
        let roomAbove = above - margin
        let roomBelow = size.height - below - margin
        let bestRoom = max(roomAbove, roomBelow)
        let includesFooter = bestRoom >= rowH + 2 * listPadding + footerH
        let wanted = CGFloat(min(menu.items.count, maxRows)) * rowH + 2 * listPadding
            + (includesFooter ? footerH : 0)
        if wanted <= roomAbove || roomAbove >= roomBelow {
            let height = max(0, min(wanted, roomAbove))
            return CGRect(x: x, y: above - height, width: width, height: height)
        }
        return CGRect(x: x, y: below, width: width, height: max(0, min(wanted, roomBelow)))
    }
}
