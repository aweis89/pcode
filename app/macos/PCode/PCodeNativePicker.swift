import AppKit
import SwiftUI

/// A `PCodePicker` drawn the macOS way, for Swift panes: system fonts, a rounded
/// search field, a title over each row's detail and a checkmark on the current
/// row, as the composer's effort popover draws them. `PCodePicker` still does the
/// filtering, the keys and the answer. Terminal panes keep `PCodePickerView`, which
/// draws the same lists in the terminal's font and colors.
struct PCodeNativePickerView: View {
    /// How the list sizes: a popover's grows with its rows up to a cap; a sheet's fills.
    enum Sizing {
        case fit(maxHeight: CGFloat)
        case fill
    }

    /// What a row shows: a title, and a quieter line under it (empty for none).
    struct RowText {
        let title: String
        let subtitle: String
    }

    @ObservedObject var picker: PCodePicker
    let title: String
    let icon: String
    /// The key that opens it, shown in the header as the effort popover shows its own.
    var shortcut: String?
    var placeholder = "Search"
    /// Show the list's own note (`Payload.header`) under the search field; off where
    /// the placeholder already says it.
    var showsNote = true
    var sizing: Sizing = .fit(maxHeight: 340)
    /// A close button in the header, for a sheet (a popover closes on a click outside).
    var onClose: (() -> Void)?
    var rowText: (PCodePicker.Row) -> RowText = Self.defaultText

    @State private var listHeight: CGFloat?
    /// The row the pointer last selected, which the list must not scroll to.
    @State private var hovered: Int?
    /// Where the pointer was when it last selected a row: rows scrolling under a
    /// pointer that stays put don't take the selection from the keyboard.
    @State private var pointer: CGPoint?

    static let estimatedRowHeight: CGFloat = 38
    /// How far each level of a nested list (`/copy`'s code blocks) is indented.
    static let indent: CGFloat = 14

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            searchField
            if showsNote, let note = picker.payload?.header, !note.isEmpty {
                Text(note)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .padding(.horizontal, 4)
            }
            Divider()
            list
            if !picker.status.isEmpty {
                Text(picker.status)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .padding(.horizontal, 4)
            }
        }
        .padding(10)
        .opacity(picker.busy ? 0.6 : 1)
        // A pointer the list opened under hasn't chosen anything yet.
        .onAppear { pointer = NSEvent.mouseLocation }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 8)
            if let shortcut {
                Text(shortcut)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close (Esc)")
            }
        }
        .padding(.horizontal, 4)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            ZStack(alignment: .leading) {
                if picker.query.isEmpty {
                    Text(placeholder)
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 2)
                        .allowsHitTesting(false)
                }
                PCodeNativePickField(picker: picker)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.06)))
    }

    @ViewBuilder
    private var list: some View {
        if picker.rows.isEmpty {
            Text(picker.emptyText)
                .font(.system(size: 11))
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
                    LazyVStack(alignment: .leading, spacing: 2) {
                        // Indices, not an enumerated copy of a list that can be thousands long.
                        ForEach(picker.rows.indices, id: \.self) { index in
                            rowView(picker.rows[index], index: index, checks: checks).id(index)
                        }
                    }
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
                .onAppear { proxy.scrollTo(picker.selected, anchor: .center) }
                .onChange(of: picker.selected) { index in
                    if index == hovered { hovered = nil } else { proxy.scrollTo(index) }
                }
            }
        }
    }

    private var fills: Bool {
        if case .fill = sizing { return true }
        return false
    }

    /// A popover's list height: its rows', up to the cap. Nil fills.
    private var fittedHeight: CGFloat? {
        guard case .fit(let maxHeight) = sizing else { return nil }
        return min(maxHeight, listHeight ?? CGFloat(picker.rows.count) * Self.estimatedRowHeight)
    }

    private func rowView(_ row: PCodePicker.Row, index: Int, checks: Bool) -> some View {
        let current = row.marker == "current"
        let highlighted = index == picker.selected
        let text = rowText(row)
        let depth = PCodePickGuide.cells(row.guide).count
        let badge = current || row.marker == PCodePicker.customMarker ? "" : row.marker
        return Button {
            picker.select(index)
            picker.accept()
        } label: {
            HStack(spacing: 8) {
                if checks {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .opacity(current ? 1 : 0)
                        .frame(width: 12, alignment: .center)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(text.title)
                        .font(.system(size: 12, weight: current ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !text.subtitle.isEmpty {
                        Text(text.subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.leading, CGFloat(depth) * Self.indent)
                Spacer(minLength: 0)
                if !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.08)))
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(highlighted ? Color.primary.opacity(0.08) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onContinuousHover { phase in
            guard case .active = phase else { return }
            let location = NSEvent.mouseLocation
            guard location != pointer else { return }
            pointer = location
            guard index != picker.selected else { return }
            hovered = index
            picker.select(index)
        }
    }

    /// A row's label over its detail; a typed custom entry says so.
    static func defaultText(_ row: PCodePicker.Row) -> RowText {
        RowText(title: row.label, subtitle: row.marker == PCodePicker.customMarker ? "Custom" : row.detail)
    }

    /// A model row's name over its provider: `anthropic:claude-x` is "claude-x" over
    /// "Anthropic", `team:duo` is "duo" over "Team · lead → worker"; a typed custom id says so.
    static func modelText(_ row: PCodePicker.Row) -> RowText {
        let parts = row.id.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return defaultText(row) }
        let custom = row.marker == PCodePicker.customMarker
        if parts[0] == "team" {
            let subtitle: String
            if custom {
                subtitle = "Custom team"
            } else if row.detail.isEmpty || row.detail == "Model team" {
                subtitle = "Model team"
            } else {
                let compact = row.detail
                    .components(separatedBy: " → ")
                    .map(PCodeModelTeamInfo.shortModelName)
                    .joined(separator: " → ")
                subtitle = "Team · \(compact)"
            }
            return RowText(title: parts[1], subtitle: subtitle)
        }
        let provider = PCodeNativeCommands.providerNames[parts[0]] ?? parts[0]
        return RowText(title: parts[1], subtitle: custom ? "Custom model · \(provider)" : provider)
    }

    /// A file row's name over the folder it is in (`src/app/main.swift` is "main.swift"
    /// over "src/app").
    static func fileText(_ row: PCodePicker.Row) -> RowText {
        let path = row.id as NSString
        let folder = path.deletingLastPathComponent
        return RowText(title: path.lastPathComponent, subtitle: folder)
    }
}

/// The search line: `PCodePicker`'s AppKit field (so arrows, Return and Esc reach the
/// picker before the field editor), in the system font.
struct PCodeNativePickField: NSViewRepresentable {
    @ObservedObject var picker: PCodePicker

    func makeNSView(context: Context) -> PCodePickField {
        let field = PCodePickField()
        field.picker = picker
        field.delegate = field
        // A popover's window doesn't become key on its own.
        field.takesWindowKey = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byTruncatingTail
        field.font = .systemFont(ofSize: 12)
        field.textColor = .labelColor
        field.editor?.insertionPointColor = .labelColor
        picker.field = field
        return field
    }

    func updateNSView(_ field: PCodePickField, context: Context) {
        // A replacing picker in the same view: the field answers to it now.
        if field.picker !== picker {
            field.picker = picker
            picker.field = field
        }
        if field.stringValue != picker.query { field.stringValue = picker.query }
    }
}

extension View {
    /// A popover off this view while `picker` is set. Closing it any other way than
    /// a pick (a click outside) calls `dismiss`, which should cancel the picker.
    func pickerPopover<Popover: View>(
        _ picker: PCodePicker?, dismiss: @escaping () -> Void,
        @ViewBuilder content: @escaping (PCodePicker) -> Popover
    ) -> some View {
        modifier(PCodePickerPopover(picker: picker, dismiss: dismiss, popover: content))
    }
}

private struct PCodePickerPopover<Popover: View>: ViewModifier {
    let picker: PCodePicker?
    let dismiss: () -> Void
    let popover: (PCodePicker) -> Popover

    /// The last picker shown, so the popover isn't blank while it fades out.
    @State private var shown: PCodePicker?

    func body(content: Content) -> some View {
        content
            .popover(
                isPresented: Binding(get: { picker != nil }, set: { if !$0 { dismiss() } }),
                arrowEdge: .top
            ) {
                if let current = picker ?? shown {
                    // A new picker: a fresh view and search field.
                    popover(current).id(ObjectIdentifier(current))
                        // Closed for good: let the last list (a whole workspace's files) go.
                        .onDisappear { if picker == nil { shown = nil } }
                }
            }
            .onAppear { if let picker { shown = picker } }
            .onChange(of: picker.map(ObjectIdentifier.init)) { _ in
                if let picker { shown = picker }
            }
    }
}
