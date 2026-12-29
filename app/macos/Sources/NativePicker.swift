import AppKit
import SwiftUI

/// A `TerminalPicker` drawn the macOS way, for Swift panes: system fonts, a rounded
/// search field, a title over each row's detail and a checkmark on the current
/// row, as the app's other cards draw them. `TerminalPicker` still does the
/// filtering, the keys and the answer. Terminal panes keep `PickerView`, which
/// draws the same lists in the terminal's font and colors.
struct NativePickerView: View {
    /// How the list sizes: a popover's grows with its rows up to a cap; a sheet's fills.
    enum Sizing {
        case fit(maxHeight: CGFloat)
        case fill
    }

    /// What a row shows: a title, and a quieter line under it (empty for none).
    struct RowText {
        let title: String
        let subtitle: String
        /// A model row's provider (or `team`, `chain`), whose icon leads the row.
        var provider: String?
        /// A model row's raw model id, when the leading icon may come from the model family.
        var model: String?
    }

    @ObservedObject var picker: TerminalPicker
    let title: String
    let icon: String
    /// The key that opens it, shown in the header.
    var shortcut: String?
    var placeholder = "Search"
    /// Show the list's own note (`Payload.header`) under the search field; off where
    /// the placeholder already says it.
    var showsNote = true
    var sizing: Sizing = .fit(maxHeight: 340)
    /// A close button in the header, for a sheet (a popover closes on a click outside).
    var onClose: (() -> Void)?
    var rowText: (TerminalPicker.Row) -> RowText = Self.defaultText
    /// A control over the search field (the model card's Lead and Workers).
    var accessory: AnyView?
    /// A control under the list (the model card's default for new sessions).
    var footer: AnyView?
    /// A column beside the list (the model card's effort levels), which takes the arrows
    /// while `picker.columnIndex` is set.
    var column: AnyView?

    @State private var listHeight: CGFloat?
    /// The row the pointer last selected, which the list must not scroll to.
    @State private var hovered: Int?
    @State private var pointer = CardPointer()

    static let estimatedRowHeight: CGFloat = 38
    /// How far each level of a nested list (`/copy`'s code blocks) is indented.
    static let indent: CGFloat = 14

    @Environment(\.pcodeCardStyle) private var cardStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var highlightNamespace

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if let column {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 8) { listSection }
                    CardDivider(axis: .vertical)
                    column
                }
                // The divider is as tall as the taller side.
                .fixedSize(horizontal: false, vertical: true)
            } else {
                listSection
            }
            if let footer {
                CardDivider()
                footer
            }
        }
        .padding(FloatingCard.padding)
        .opacity(picker.busy ? 0.6 : 1)
        // A pointer the list opened under hasn't chosen anything yet.
        .onAppear { pointer.reset(to: NSEvent.mouseLocation) }
    }

    @ViewBuilder
    private var listSection: some View {
        if let accessory {
            accessory
        }
        searchField
        if showsNote, let note = picker.payload?.header, !note.isEmpty {
            Text(note)
                .cardFont(.detail)
                .foregroundStyle(.tertiary)
                .lineLimit(2)
                .padding(.horizontal, 4)
        }
        CardDivider()
        list
        if !picker.status.isEmpty {
            Text(picker.status)
                .cardFont(.detail, weight: .medium)
                .foregroundStyle(.orange)
                .lineLimit(2)
                .padding(.horizontal, 4)
        }
    }

    private var header: some View {
        CardHeader(icon: icon, title: title, shortcut: shortcut) {
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .cardFont(.caption, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close (Esc)")
                .accessibilityLabel("Close")
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .cardFont(.detail, weight: .medium)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            ZStack(alignment: .leading) {
                if picker.query.isEmpty {
                    Text(placeholder)
                        .cardFont(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                NativePickField(picker: picker, placeholder: placeholder)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: FloatingCard.rowRadius, style: .continuous)
                .fill(cardStyle?.palette.field ?? Color.primary.opacity(0.06)))
    }

    @ViewBuilder
    private var list: some View {
        if picker.rows.isEmpty {
            Text(picker.emptyText)
                .cardFont(.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, maxHeight: fills ? .infinity : nil, alignment: .topLeading)
        } else {
            // The checkmark column only when some row is the current one.
            let checks = picker.hasCurrentRow
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        // Indices, not an enumerated copy of a list that can be thousands long.
                        ForEach(picker.rows.indices, id: \.self) { index in
                            VStack(alignment: .leading, spacing: 1) {
                                if let heading = Self.heading(at: index, in: picker.rows, query: picker.query) {
                                    Text(heading)
                                        .cardFont(.caption, weight: .semibold)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.top, index == 0 ? 0 : 8)
                                        .padding(.bottom, 2)
                                        .accessibilityAddTraits(.isHeader)
                                }
                                rowView(picker.rows[index], index: index, checks: checks)
                            }
                            .id(index)
                        }
                    }
                    .animation(Motion.selectionGlide(reduceMotion: reduceMotion), value: picker.selected)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        // Only a popover sizes to its rows, and only up to its cap: past
                        // that, a lazy list's shifting estimates mustn't re-render it.
                        guard case .fit(let maxHeight) = sizing else { return }
                        let capped = min(height, maxHeight)
                        if capped != listHeight { listHeight = capped }
                    }
                }
                .frame(height: fittedHeight)
                .frame(maxHeight: fills ? .infinity : nil)
                .onAppear {
                    if let target = Self.initialScrollTarget(
                        selected: picker.selected,
                        rows: picker.rows,
                        query: picker.query,
                        viewportHeight: initialViewportHeight
                    ) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
                .onChange(of: picker.selected) { _, index in
                    if index == hovered {
                        hovered = nil
                    } else {
                        proxy.scrollTo(index)
                        // The search field keeps the keyboard; say which row the arrows reached.
                        if picker.rows.indices.contains(index) {
                            let text = rowText(picker.rows[index])
                            CardAccessibility.announceHighlight(
                                CardAccessibility.label(text.title, text.subtitle))
                        }
                    }
                }
            }
        }
    }

    /// The heading over a row that starts the models used most, or the rest after them.
    /// A search lists its matches flat.
    static func heading(at index: Int, in rows: [TerminalPicker.Row], query: String) -> String? {
        let pinned = rows[index].pinned
        guard query.isEmpty, pinned != (index > 0 && rows[index - 1].pinned) else { return nil }
        return pinned ? "Frequent" : "All models"
    }

    private var fills: Bool {
        if case .fill = sizing { return true }
        return false
    }

    /// Whether opening the picker should scroll to `selected`.
    /// When the entire list fits or `selected` already sits cleanly within the initial top
    /// viewport, stay scrolled to the top so row 0 is never sliced in half by `.center` anchoring.
    static func initialScrollTarget(
        selected: Int,
        rows: [TerminalPicker.Row],
        query: String,
        viewportHeight: CGFloat,
        estimatedRowHeight: CGFloat = Self.estimatedRowHeight
    ) -> Int? {
        guard !rows.isEmpty, selected > 0, selected < rows.count, viewportHeight > 0 else { return nil }
        let headingHeight: CGFloat = 24
        let totalHeadings = rows.indices.reduce(0) { count, idx in
            count + (heading(at: idx, in: rows, query: query) != nil ? 1 : 0)
        }
        let totalEstimatedHeight = CGFloat(rows.count) * estimatedRowHeight + CGFloat(totalHeadings) * headingHeight
        if totalEstimatedHeight <= viewportHeight {
            return nil
        }
        let headingsUpToSelected = (0...selected).reduce(0) { count, idx in
            count + (heading(at: idx, in: rows, query: query) != nil ? 1 : 0)
        }
        let selectedBottom = CGFloat(selected + 1) * estimatedRowHeight + CGFloat(headingsUpToSelected) * headingHeight
        if selectedBottom <= viewportHeight - estimatedRowHeight {
            return nil
        }
        return selected
    }

    private var initialViewportHeight: CGFloat {
        switch sizing {
        case .fit(let maxHeight): maxHeight
        case .fill: 340
        }
    }

    /// A popover's list height: its rows', up to the cap. Nil fills.
    private var fittedHeight: CGFloat? {
        guard case .fit(let maxHeight) = sizing else { return nil }
        return min(maxHeight, listHeight ?? CGFloat(picker.rows.count) * Self.estimatedRowHeight)
    }

    private func rowView(_ row: TerminalPicker.Row, index: Int, checks: Bool) -> some View {
        let current = row.marker == "current"
        let highlighted = index == picker.selected && picker.columnIndex == nil
        let text = rowText(row)
        let depth = PickGuide.cells(row.guide).count
        let badge = current || row.marker == TerminalPicker.customMarker ? "" : row.marker
        return Button {
            picker.select(index)
            picker.accept()
        } label: {
            CardRow(highlighted: highlighted, current: current, showsCheck: checks,
                         namespace: highlightNamespace) {
                if let provider = text.provider {
                    ModelRowIcon(provider: provider, model: text.model)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(text.title)
                        .cardFont(.body, weight: .medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !text.subtitle.isEmpty {
                        Text(text.subtitle)
                            .cardFont(.detail)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.leading, CGFloat(depth) * Self.indent)
                Spacer(minLength: 0)
                if !badge.isEmpty {
                    CardBadge(text: badge)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(CardAccessibility.label(text.title, text.subtitle))
        .accessibilityAddTraits(current ? .isSelected : [])
        .onContinuousHover { phase in
            guard case .active = phase else { return }
            guard pointer.moved(to: NSEvent.mouseLocation), index != picker.selected else { return }
            hovered = index
            picker.select(index)
        }
    }

    /// A row's label over its detail; a typed custom entry says so.
    static func defaultText(_ row: TerminalPicker.Row) -> RowText {
        RowText(title: row.label, subtitle: row.marker == TerminalPicker.customMarker ? "Custom" : row.detail)
    }

    /// A model row's name over its provider (and its detail):
    /// `anthropic:claude-x` is "claude-x" over "Anthropic", `team:duo` is "duo" over
    /// "Team · lead → worker"; a typed custom id says so.
    static func modelText(_ row: TerminalPicker.Row) -> RowText {
        let parts = row.id.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            var text = defaultText(row)
            if row.id == ModelPickerWorkers.sameID || row.id == AutoPickInfo.spec { text.provider = row.id }
            return text
        }
        let custom = row.marker == TerminalPicker.customMarker
        if parts[0] == "team" {
            let subtitle: String
            if custom {
                subtitle = "Custom team"
            } else if row.detail.isEmpty || row.detail == "Model team" {
                subtitle = "Model team"
            } else {
                let compact = row.detail
                    .components(separatedBy: " → ")
                    .map(ModelTeamInfo.shortModelName)
                    .joined(separator: " → ")
                subtitle = "Team · \(compact)"
            }
            return RowText(title: parts[1], subtitle: subtitle, provider: parts[0])
        }
        let provider = NativeCommands.providerNames[parts[0]] ?? parts[0]
        if custom {
            return RowText(title: parts[1], subtitle: "Custom model · \(provider)", provider: parts[0], model: parts[1])
        }
        return RowText(
            title: parts[1], subtitle: row.detail.isEmpty ? provider : "\(provider) · \(row.detail)",
            provider: parts[0], model: parts[1])
    }

    /// A file row's name over the folder it is in (`src/app/main.swift` is "main.swift"
    /// over "src/app").
    static func fileText(_ row: TerminalPicker.Row) -> RowText {
        let path = row.id as NSString
        let folder = path.deletingLastPathComponent
        return RowText(title: path.lastPathComponent, subtitle: folder)
    }
}

/// The search line: `TerminalPicker`'s AppKit field (so arrows, Return and Esc reach the
/// picker before the field editor), in the card's body font and colors.
struct NativePickField: NSViewRepresentable {
    @ObservedObject var picker: TerminalPicker
    var placeholder = "Search"

    func makeNSView(context: Context) -> PickField {
        let field = PickField()
        field.picker = picker
        field.delegate = field
        // A sheet's window may not be key when the list arrives.
        field.takesWindowKey = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byTruncatingTail
        field.setAccessibilityPlaceholderValue(placeholder)
        style(field, context.environment.pcodeCardStyle)
        picker.field = field
        return field
    }

    func updateNSView(_ field: PickField, context: Context) {
        // A replacing picker in the same view: the field answers to it now.
        if field.picker !== picker {
            field.picker = picker
            picker.field = field
        }
        style(field, context.environment.pcodeCardStyle)
        if field.stringValue != picker.query { field.stringValue = picker.query }
    }

    private func style(_ field: PickField, _ style: CardStyle?) {
        let font = (style?.fonts ?? .current).nsFont(.body)
        let color = style?.palette.foreground.nsColor ?? .labelColor
        if field.font != font { field.font = font }
        if field.textColor != color {
            field.textColor = color
            field.editor?.insertionPointColor = color
        }
    }
}

extension View {
    /// A floating card off this view while `picker` is set. Closing it any other way
    /// than a pick (a click outside, Esc on an empty search) calls `dismiss`, which
    /// should cancel the picker.
    func pickerPopover<Popover: View>(
        _ picker: TerminalPicker?, dismiss: @escaping () -> Void,
        @ViewBuilder content: @escaping (TerminalPicker) -> Popover
    ) -> some View {
        floatingCard(isPresented: Binding(get: { picker != nil }, set: { if !$0 { dismiss() } })) {
            if let picker {
                // A new picker: a fresh view and search field.
                content(picker).id(ObjectIdentifier(picker))
            }
        }
    }
}
