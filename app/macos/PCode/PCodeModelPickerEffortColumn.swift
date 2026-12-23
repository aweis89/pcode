import AppKit
import SwiftUI

/// What the effort column of the composer's model card lists, and what a pick does.
/// On the Model tab it is the session's own effort: always the checked model's, never the
/// highlighted one's, which the pointer changes on its way to the column. On the Workers
/// tab it is the effort workers run at when that tab's lead leads.
@MainActor
struct PCodeModelPickerEffort {
    let picker: PCodePicker
    let session: PCodeComposerSession
    var store: PCodeAgentSettingsStore = .shared

    /// The session's model, or the lead the Workers tab is for.
    var model: String { picker.layerTag ?? session.state.model }

    /// The levels to choose from, low to high after `default`; empty when effort can't be set.
    var levels: [String] {
        if let lead = picker.layerTag {
            guard PCodeModelPickerWorkers.takesEffort(lead: lead, store: store) else { return [] }
            return ["default"] + PCodeAgentSettings.workerEffortLevels
        }
        guard PCodeSessionMetadataDisplay.normalizedEffort(session.state.effort) != nil else { return [] }
        return PCodeEffortPopover.options(model: model).map(\.id)
    }

    var current: String? {
        if let lead = picker.layerTag {
            return PCodeModelPickerWorkers.effort(lead: lead, store: store) ?? "default"
        }
        return PCodeSessionMetadataDisplay.normalizedEffort(session.state.effort)?.lowercased()
    }

    func select(_ level: String) {
        guard levels.contains(level) else { return }
        if picker.layerTag != nil {
            keepingColumn {
                PCodeModelPickerWorkers.setEffort(level == "default" ? nil : level, picker: picker, store: store)
            }
            return
        }
        let changed = level != current
        // Closed first: a host waiting on this picker hears "cancelled" before the change.
        picker.cancel()
        if changed { session.setEffort(level) }
    }

    /// The effort chords (⌥⌘N / ⌥⌘P), which leave the card open.
    func step(up: Bool) {
        keepingColumn {
            if picker.layerTag != nil {
                PCodeModelPickerWorkers.stepEffort(up: up, picker: picker, store: store)
            } else {
                session.adjustEffort(up ? 1 : -1)
            }
        }
    }

    /// Saving a worker effort rebuilds the list, which takes the arrows back: return them to
    /// the column if they were there.
    private func keepingColumn(_ change: () -> Void) {
        let inColumn = picker.columnIndex != nil
        change()
        if inColumn { moveToCurrent() }
    }

    /// Put the arrows on the current level.
    func moveToCurrent() {
        picker.columnIndex = levels.isEmpty ? nil : current.flatMap(levels.firstIndex(of:)) ?? 0
    }

    /// The search field's keys: → past the end of the search moves into the column, and ← or
    /// Esc back; in the column the arrows move and Return picks. True when it took the key.
    func handle(_ selector: Selector, caretAtEnd: Bool) -> Bool {
        let levels = levels
        guard let index = picker.columnIndex else {
            guard selector == #selector(NSResponder.moveRight(_:)), caretAtEnd, !levels.isEmpty else { return false }
            moveToCurrent()
            return true
        }
        switch selector {
        case #selector(NSResponder.moveUp(_:)):
            picker.columnIndex = max(index - 1, 0)
        case #selector(NSResponder.moveDown(_:)):
            picker.columnIndex = min(index + 1, levels.count - 1)
        case #selector(NSResponder.moveLeft(_:)), #selector(NSResponder.cancelOperation(_:)):
            picker.columnIndex = nil
        case #selector(NSResponder.moveRight(_:)):
            break
        case #selector(NSResponder.insertNewline(_:)):
            if levels.indices.contains(index) { select(levels[index]) }
        default:
            return false
        }
        return true
    }
}

/// The effort levels beside the model list in the composer's model card.
struct PCodeModelPickerEffortColumn: View {
    @ObservedObject var picker: PCodePicker
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject private var store = PCodeAgentSettingsStore.shared

    static let width: CGFloat = 150

    @State private var hovered: String?
    @Namespace private var highlightNamespace

    var body: some View {
        let effort = PCodeModelPickerEffort(picker: picker, session: session, store: store)
        let levels = effort.levels
        VStack(alignment: .leading, spacing: 6) {
            heading(model: effort.model)
            if levels.isEmpty {
                Text(picker.layerTag == nil ? "This model has no effort setting" : "Chain members keep their own effort")
                    .cardFont(.detail)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(levels.enumerated()), id: \.element) { index, level in
                        row(level, index: index, effort: effort)
                    }
                }
            }
        }
        .frame(width: Self.width, alignment: .topLeading)
        .onAppear { [picker, session] in
            picker.onCommand = { [weak picker, weak session] selector, caretAtEnd in
                guard let picker, let session else { return false }
                return MainActor.assumeIsolated {
                    PCodeModelPickerEffort(picker: picker, session: session).handle(selector, caretAtEnd: caretAtEnd)
                }
            }
        }
        .onDisappear { picker.onCommand = nil }
        // The host answers an effort chord later.
        .onChange(of: effort.current) { _, _ in
            if picker.columnIndex != nil { effort.moveToCurrent() }
        }
        .onChange(of: picker.columnIndex) { _, index in
            // The search field keeps the keyboard; say which level the arrows reached.
            guard let index, levels.indices.contains(index) else { return }
            PCodeCardAccessibility.announceHighlight(PCodeCardAccessibility.label(
                "\(PCodeComposerCompaction.effortName(levels[index])) effort",
                levels[index] == effort.current ? "selected" : ""))
        }
    }

    private func heading(model: String) -> some View {
        let workers = picker.layerTag != nil
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Text(workers ? "Worker effort" : "Effort")
                    .cardFont(.body, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if !workers, let chords = PCodeShortcutAction.effortHint {
                    Text(chords)
                        .cardFont(.monoCaption, weight: .medium)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            if !model.isEmpty {
                let name = PCodeSessionAgents.shortModelName(model)
                Text(workers ? "When \(name) leads" : name)
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
            }
            if !workers, let deadline = session.state.activeReasoningDeadline {
                Text("Until \(deadline.formatted(date: .omitted, time: .shortened))")
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
                    .help("Reasoning deadline: \(deadline.formatted(date: .abbreviated, time: .shortened))")
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 4)
    }

    private func row(_ level: String, index: Int, effort: PCodeModelPickerEffort) -> some View {
        let current = level == effort.current
        let detail = picker.layerTag != nil && level == "default"
            ? "The worker model's own effort"
            : PCodeEffortPopover.options(model: effort.model).first { $0.id == level }?.subtitle ?? ""
        return Button { effort.select(level) } label: {
            PCodeCardRow(
                highlighted: picker.columnIndex.map { $0 == index } ?? (hovered == level),
                current: current, showsCheck: true, namespace: highlightNamespace
            ) {
                Text(PCodeComposerCompaction.effortName(level))
                    .cardFont(.body, weight: .medium)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = level } else if hovered == level { hovered = nil }
        }
        .help(detail)
        .accessibilityLabel("\(PCodeComposerCompaction.effortName(level)) effort")
        .accessibilityHint(detail)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

extension View {
    /// The effort chords while a model picker has the keyboard: its Workers tab's lead, or
    /// `session`'s own effort on the Model tab (nil leaves them to the app there).
    func modelPickerEffortChords(_ picker: PCodePicker, session: PCodeComposerSession? = nil) -> some View {
        onAppear { [weak session] in
            picker.onKey = { [weak picker, weak session] event in
                guard let picker, picker.layerTag != nil || session != nil else { return false }
                return MainActor.assumeIsolated {
                    let shortcuts = PCodeShortcutStore.shared
                    let up = shortcuts.matches(.effortUp, event)
                    guard up || shortcuts.matches(.effortDown, event) else { return false }
                    if let session {
                        PCodeModelPickerEffort(picker: picker, session: session).step(up: up)
                    } else {
                        PCodeModelPickerWorkers.stepEffort(up: up, picker: picker)
                    }
                    return true
                }
            }
        }
        .onDisappear { picker.onKey = nil }
    }
}
