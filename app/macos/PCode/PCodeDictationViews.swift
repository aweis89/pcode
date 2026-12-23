import SwiftUI

/// The composer toolbar's microphone: starts dictation (`PCodeDictation`).
struct PCodeDictationMicButton: View {
    let session: any PCodeDictationTarget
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

/// Takes the controls row's place while a composer is dictating (`PCodeComposerFrame`): live
/// input levels, the elapsed time, and Cancel / Done. The draft stays in view beside it.
struct PCodeDictationBar: View {
    @ObservedObject var dictation: PCodeDictation
    let accent: NSColor
    var scale: CGFloat = 1
    /// Stops the running turn, when there is one.
    var onStop: (() -> Void)?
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
            if let onStop { PCodeStripStopButton(help: "Stop turn", action: onStop) }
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

/// How the dictation bar draws input levels (Settings › Speech).
enum PCodeDictationWaveformStyle: String, CaseIterable, Identifiable {
    /// Scrolling bars of recent levels, like Voice Memos.
    case bars
    /// Layered sine curves swelling with the current level, like Siri.
    case wave

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bars: "Bars"
        case .wave: "Wave"
        }
    }
}

/// The meter's levels, drawn as `PCodeDictationWaveformStyle`. The levels are real input, so
/// silence draws flat and a muted microphone is obvious.
///
/// Samples arrive ~40 times a second; a display-rate `TimelineView` glides between them (bars
/// scroll by a fraction of a bar, the wave's amplitude eases) so nothing steps. It pauses when
/// not listening or with Reduce Motion, and then just draws the current levels.
struct PCodeDictationWaveform: View {
    @ObservedObject var meter: PCodeDictationMeter
    let accent: NSColor
    var active = true
    @ObservedObject private var prefs = PCodeSpeechPreferences.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let animating = active && !reduceMotion
        TimelineView(.animation(paused: !animating)) { timeline in
            let phase = animating
                ? Self.scrollPhase(elapsed: CACurrentMediaTime() - meter.lastPushAt, interval: meter.interval)
                : 1
            let time = animating ? timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600) : 0
            Canvas { context, size in
                switch prefs.waveformStyle {
                case .bars: drawBars(in: &context, size: size, phase: phase)
                case .wave: drawWave(in: &context, size: size, phase: phase, time: time)
                }
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: Bars

    private func drawBars(in context: inout GraphicsContext, size: CGSize, phase: CGFloat) {
        let levels = meter.levels
        // One sample is always half-scrolled out at an edge, so lay out one slot fewer.
        guard levels.count > 1, size.width > 0 else { return }
        let pitch = size.width / CGFloat(levels.count - 1)
        let barWidth = max(1.5, pitch * 0.58)
        let minHeight = barWidth
        let base = Color(nsColor: accent)
        let dim: Double = active ? 1 : 0.4
        for (index, level) in levels.enumerated() {
            let center = Self.barCenter(index: index, phase: phase, pitch: pitch)
            guard center > -barWidth, center < size.width + barWidth else { continue }
            let position = min(1, max(0, center / size.width))
            let height = max(minHeight, Self.gain(level) * Self.edgeTaper(position) * size.height)
            let rect = CGRect(x: center - barWidth / 2, y: (size.height - height) / 2, width: barWidth, height: height)
            let opacity = Self.barOpacity(position) * dim
            context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(base.opacity(opacity)))
        }
    }

    // MARK: Wave

    /// (cycles across the width, speed in radians a second, amplitude share, opacity, line width)
    private static let curves: [(frequency: CGFloat, speed: CGFloat, amplitude: CGFloat, opacity: Double, width: CGFloat)] = [
        (1.6, 4.6, 1.00, 0.95, 1.6),
        (2.4, -3.4, 0.72, 0.55, 1.2),
        (1.1, 2.6, 0.55, 0.40, 1.0),
        (3.2, -5.8, 0.38, 0.30, 1.0),
    ]

    private func drawWave(in context: inout GraphicsContext, size: CGSize, phase: CGFloat, time: TimeInterval) {
        let levels = meter.levels
        guard let newest = levels.last, size.width > 0 else { return }
        let previous = levels.count > 1 ? levels[levels.count - 2] : newest
        let level = Self.interpolate(from: previous, to: newest, phase: phase)
        let amplitude = Self.gain(level) * (size.height / 2 - 1)
        let midY = size.height / 2
        let base = Color(nsColor: accent)
        let dim: Double = active ? 1 : 0.4
        let step: CGFloat = 1
        for (index, curve) in Self.curves.enumerated().reversed() {
            // A slow per-curve swell keeps the layers from moving in lockstep.
            let swell = 0.78 + 0.22 * sin(CGFloat(time) * 0.9 + CGFloat(index) * 1.7)
            var path = Path()
            var x: CGFloat = 0
            while x <= size.width {
                let y = midY + Self.waveOffset(
                    position: x / size.width, time: time, amplitude: amplitude * curve.amplitude * swell,
                    frequency: curve.frequency, speed: curve.speed, phaseOffset: CGFloat(index) * 0.9)
                if x == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                x += step
            }
            if index == 0 {
                var fill = path
                fill.addLine(to: CGPoint(x: size.width, y: midY))
                fill.addLine(to: CGPoint(x: 0, y: midY))
                fill.closeSubpath()
                context.fill(fill, with: .color(base.opacity(0.14 * dim)))
            }
            context.stroke(
                path, with: .color(base.opacity(curve.opacity * dim)),
                style: StrokeStyle(lineWidth: curve.width, lineCap: .round, lineJoin: .round))
        }
    }

    // MARK: Math

    /// How far (0...1) to glide from the previous sample to the newest, given seconds since it
    /// arrived and the usual gap between samples. Past one interval it holds at 1.
    nonisolated static func scrollPhase(elapsed: CFTimeInterval, interval: CFTimeInterval) -> CGFloat {
        guard interval > 0, elapsed.isFinite else { return 1 }
        return CGFloat(min(1, max(0, elapsed / interval)))
    }

    /// The x centre of bar `index` (newest last) mid-scroll: at phase 0 the newest bar is half a
    /// bar past the right edge, at phase 1 the oldest is half a bar past the left, so each push
    /// continues exactly where the last scroll ended.
    nonisolated static func barCenter(index: Int, phase: CGFloat, pitch: CGFloat) -> CGFloat {
        (CGFloat(index) + 0.5 - phase) * pitch
    }

    /// Soft gain: drops the noise floor, then a saturating curve so conversational speech
    /// (~0.4-0.55 on the 50 dB meter) fills 60-80% and a shout tops out at 1.
    nonisolated static func gain(_ level: Float, floor: Float = 0.12, knee: Float = 3) -> CGFloat {
        let gated = max(0, (min(1, level) - floor) / (1 - floor))
        return CGFloat((1 - exp(-knee * gated)) / (1 - exp(-knee)))
    }

    /// A Tukey window over `position` 0...1: full height in the middle, easing to `floor` over
    /// the outer `edge` share at both ends.
    nonisolated static func edgeTaper(_ position: CGFloat, edge: CGFloat = 0.18, floor: CGFloat = 0.3) -> CGFloat {
        let distance = max(0, min(position, 1 - position))
        guard edge > 0, distance < edge else { return 1 }
        return floor + (1 - floor) * 0.5 * (1 - cos(.pi * distance / edge))
    }

    /// Older bars (left) fade; the newest side is brightest.
    nonisolated static func barOpacity(_ position: CGFloat) -> Double {
        Double(0.28 + 0.72 * pow(max(0, min(1, position)), 1.4))
    }

    nonisolated static func interpolate(from start: Float, to end: Float, phase: CGFloat) -> Float {
        start + (end - start) * Float(max(0, min(1, phase)))
    }

    /// Siri's envelope: 1 in the middle, all but 0 at both edges.
    nonisolated static func waveAttenuation(_ position: CGFloat) -> CGFloat {
        let x = (position * 2 - 1) * 2
        return pow(4 / (4 + pow(x, 4)), 4)
    }

    /// One curve's vertical offset from the midline at `position` 0...1.
    nonisolated static func waveOffset(
        position: CGFloat, time: TimeInterval, amplitude: CGFloat,
        frequency: CGFloat, speed: CGFloat, phaseOffset: CGFloat
    ) -> CGFloat {
        amplitude * waveAttenuation(position)
            * sin(2 * .pi * frequency * position - speed * CGFloat(time) + phaseOffset)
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
