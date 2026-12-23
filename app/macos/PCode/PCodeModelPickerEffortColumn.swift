import AppKit
import SwiftUI

/// What the effort column of the composer's model card lists, and what a pick does: the effort
/// of the session's lead, or of its workers on the Workers list. Always the checked model's,
/// never the highlighted one's, which the pointer changes on its way to the column.
@MainActor
struct PCodeModelPickerEffort {
    let picker: PCodePicker
    let session: PCodeComposerSession

    private var forWorkers: Bool { picker.layerTag != nil }

    /// The model whose effort this is.
    var model: String {
        let lead = session.state.model
        return forWorkers ? session.workers.model.fixedSpec ?? lead : lead
    }

    /// The levels to choose from, low to high after `default`; empty when effort can't be set.
    var levels: [String] {
        if forWorkers {
            return PCodeAgentSettings.takesWorkerEffort(model) ? PCodeAgentSettings.workerEffortLevels : []
        }
        guard PCodeSessionMetadataDisplay.normalizedEffort(session.state.effort) != nil else { return [] }
        return PCodeEffortPopover.options(model: model).map(\.id)
    }

    var current: String? {
        forWorkers
            ? session.workers.effort
            : PCodeSessionMetadataDisplay.normalizedEffort(session.state.effort)?.lowercased()
    }

    func select(_ level: String) {
        guard levels.contains(level) else { return }
        let changed = level != current, forWorkers = forWorkers
        // Closed first: a host waiting on this picker hears "cancelled" before the change.
        picker.cancel()
        guard changed else { return }
        if forWorkers { session.setWorkerEffort(level) } else { session.setEffort(level) }
    }

    /// The effort chords (⌥⌘N / ⌥⌘P), which leave the card open.
    func step(up: Bool) {
        let inColumn = picker.columnIndex != nil
        if !forWorkers {
            session.adjustEffort(up ? 1 : -1)
        } else if !levels.isEmpty {
            session.setWorkerEffort(PCodeAgentSettings.steppedWorkerEffort(session.workers.effort, up: up))
        }
        if inColumn { moveToCurrent() }
    }

    /// Put the arrows on the current level.
    func moveToCurrent() {
        picker.columnIndex = levels.isEmpty ? nil : current.flatMap(levels.firstIndex(of:)) ?? 0
    }

    /// The search field's keys: → past the end of the search moves into the column, and ← or
    /// Esc back; in the column the arrows move and Return picks. True when it took the key.
    func handle(_ selector: Selector, caretAtEnd: Bool) -> Bool {
        if selector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
            // ⌥Return: the highlighted model, for new sessions too.
            session.acceptForNewSessions(picker)
            return true
        }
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

    static let width: CGFloat = 150

    @State private var hovered: String?
    @Namespace private var highlightNamespace

    var body: some View {
        let effort = PCodeModelPickerEffort(picker: picker, session: session)
        let levels = effort.levels
        VStack(alignment: .leading, spacing: 6) {
            heading(model: effort.model)
            if levels.isEmpty {
                Text(effort.model.hasPrefix("chain:") ? "Chain members keep their own effort" : "This model has no effort setting")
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
                if let chords = PCodeShortcutAction.effortHint {
                    Text(chords)
                        .cardFont(.monoCaption, weight: .medium)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            if !model.isEmpty {
                Text(PCodeSessionAgents.shortModelName(model))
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
    /// The effort chords while the model card has the keyboard: the list on show's effort.
    func modelPickerEffortChords(_ picker: PCodePicker, session: PCodeComposerSession) -> some View {
        onAppear { [weak session] in
            picker.onKey = { [weak picker, weak session] event in
                guard let picker, let session else { return false }
                return MainActor.assumeIsolated {
                    let shortcuts = PCodeShortcutStore.shared
                    let up = shortcuts.matches(.effortUp, event)
                    guard up || shortcuts.matches(.effortDown, event) else { return false }
                    PCodeModelPickerEffort(picker: picker, session: session).step(up: up)
                    return true
                }
            }
        }
        .onDisappear { picker.onKey = nil }
    }
}
