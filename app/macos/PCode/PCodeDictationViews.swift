import SwiftUI

/// The composer toolbar's microphone: starts dictation (`PCodeDictation`).
struct PCodeDictationMicButton: View {
    let session: PCodeComposerSession
    var scale: CGFloat = 1
    var interactive = true
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared

    var body: some View {
        let side = PCodeComposerToolbarLayout.buttonSide * scale
        Button {
            PCodeDictation.shared.toggle(session)
        } label: {
            Image(systemName: "mic")
                .font(.system(size: 12 * scale, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: side, height: side)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!interactive)
        .help(shortcuts.help("Dictate. Hold the shortcut to talk", .dictate))
        .accessibilityLabel("Dictate")
    }
}

/// Takes the toolbar's place while a composer is dictating: live input levels, the
/// elapsed time, and Cancel / Done.
struct PCodeDictationBar: View {
    @ObservedObject var dictation: PCodeDictation
    let accent: NSColor
    var scale: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let side = PCodeComposerToolbarLayout.buttonSide * scale
        HStack(spacing: 8) {
            indicator
                .frame(width: 14 * scale, height: 14 * scale)
            PCodeDictationWaveform(meter: dictation.meter, accent: accent, active: dictation.phase == .listening)
                .frame(height: 18 * scale)
                .frame(maxWidth: 220 * scale)
            if let startedAt = dictation.startedAt {
                TimelineView(.periodic(from: startedAt, by: 1)) { context in
                    Text(Self.elapsed(context.date.timeIntervalSince(startedAt)))
                        .font(.system(size: 10.5 * scale, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Text(status)
                .font(.system(size: 10.5 * scale, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button("Cancel") { PCodeDictation.shared.cancel() }
                .buttonStyle(.plain)
                .font(.system(size: 10.5 * scale, weight: .medium))
                .foregroundStyle(.secondary)
                .help("Cancel dictation and restore the draft (Esc)")
            Button {
                PCodeDictation.shared.finish()
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 11 * scale, weight: .bold))
                    .foregroundStyle(Color.white)
                    .frame(width: side, height: side)
                    .background(Circle().fill(Color(nsColor: accent)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(dictation.phase != .listening)
            .help("Finish dictation (Return); ⌘Return finishes and sends")
            .accessibilityLabel("Finish dictation")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Dictation")
        .accessibilityValue(status)
    }

    @ViewBuilder private var indicator: some View {
        switch dictation.phase {
        case .listening:
            PCodeRecordingDot(reduceMotion: reduceMotion)
        default:
            ProgressView().controlSize(.mini)
        }
    }

    private var status: String {
        switch dictation.phase {
        case .idle: ""
        case .preparing: "Getting ready…"
        case .listening: "Listening"
        case .finishing: "Finishing…"
        case .polishing: "Tidying…"
        }
    }

    nonisolated static func elapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct PCodeRecordingDot: View {
    let reduceMotion: Bool
    @State private var dim = false

    var body: some View {
        Circle()
            .fill(Color.red)
            .frame(width: 8, height: 8)
            .opacity(dim ? 0.45 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { dim = true }
            }
    }
}

/// Bars for the meter's recent levels, newest on the right. The levels are real input, so
/// silence draws flat and a muted microphone is obvious.
struct PCodeDictationWaveform: View {
    @ObservedObject var meter: PCodeDictationMeter
    let accent: NSColor
    var active = true

    var body: some View {
        Canvas { context, size in
            let levels = meter.levels
            let count = levels.count
            guard count > 0 else { return }
            let pitch = size.width / CGFloat(count)
            let barWidth = max(1.5, pitch * 0.55)
            let color = Color(nsColor: accent).opacity(active ? 0.9 : 0.35)
            for (index, level) in levels.enumerated() {
                let height = max(2, CGFloat(level) * size.height)
                let rect = CGRect(
                    x: CGFloat(index) * pitch + (pitch - barWidth) / 2,
                    y: (size.height - height) / 2,
                    width: barWidth, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(color))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Floats above the composer after the user fixes a word in dictated text: one click
/// remembers the fix. Never modal, and it takes no room in the layout.
struct PCodeDictationSuggestionChip: View {
    let offer: PCodeDictationWatch.Offer
    let foreground: Color
    let surface: Color
    let accent: NSColor
    let isDark: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "mic")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(foreground.opacity(0.55))
            Text(Self.question(offer))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(foreground.opacity(0.88))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Button("Remember") { PCodeDictation.shared.acceptSuggestion() }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color(nsColor: accent))
                .help("Use this spelling in every later dictation. Manage in Settings › Speech.")
            Button {
                PCodeDictation.shared.dismissSuggestion()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(foreground.opacity(0.5))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Not now")
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 11)
        .padding(.trailing, 7)
        .padding(.vertical, 5)
        .background(
            Capsule(style: .continuous)
                .fill(surface)
                .shadow(color: .black.opacity(isDark ? 0.30 : 0.10), radius: 8, y: 2))
        .overlay(Capsule(style: .continuous).strokeBorder(foreground.opacity(0.12), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Dictation correction")
    }

    nonisolated static func question(_ offer: PCodeDictationWatch.Offer) -> String {
        switch offer {
        case .pair(let heard, let meant): "Always write “\(meant)” for “\(heard)”?"
        case .term(let term): "Always spell it “\(term)”?"
        }
    }
}
