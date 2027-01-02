import AppKit
import SwiftUI

/// Picks lines in a diff by clicking: one picks a line, with Shift the lines from the last one
/// clicked, and the only line picked lets go of it.
struct DiffLinePicker {
    private(set) var selection: DiffSelection?
    private var anchor: Int?

    mutating func click(_ line: DiffLine, in path: String, extends: Bool) {
        guard let number = line.referenceLineNumber else { return }
        if extends, let anchor, selection?.path == path {
            selection = DiffSelection(path: path, startLine: anchor, endLine: number)
            return
        }
        let clicked = DiffSelection(path: path, startLine: number, endLine: number)
        if selection == clicked { return clear() }
        (selection, anchor) = (clicked, number)
    }

    mutating func clear() { (selection, anchor) = (nil, nil) }
}

/// What can be done with the lines picked in a diff, floating over its corner.
struct DiffSelectionBar: View {
    let selection: DiffSelection
    /// Off in a card too narrow for it.
    var showsName = true
    let reference: () -> Void
    var openInEditor: (() -> Void)?
    let clear: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        HStack(spacing: 8) {
            if showsName {
                Text(selection.promptReference)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: 200, alignment: .leading)
            }

            Button(action: reference) {
                HStack(spacing: 4) {
                    Image(systemName: "text.quote")
                        .font(.system(size: 10.5))
                    Text("Reference (⌘L)")
                        .font(.system(size: 11, weight: .semibold))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.accentColor)
                )
                .foregroundStyle(.pcodeOnAccent)
            }
            .buttonStyle(.plain)

            if let openInEditor {
                Button(action: openInEditor) {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Open selected line in Editor (⌘O)")
            }

            Button(action: clear) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Clear selection (Esc)")
            .accessibilityLabel("Clear selection")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.16), radius: 8, y: 3)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.primary.opacity(isDark ? 0.16 : 0.10), lineWidth: 0.75)
        )
    }
}

/// The bar in a card: it works though the card's window is never key, and leaves the keyboard
/// where it is.
final class DiffSelectionBarHost: NSHostingView<DiffSelectionBar> {
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
